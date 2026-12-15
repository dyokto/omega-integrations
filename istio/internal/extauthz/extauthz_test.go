package extauthz_test

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	authv3 "github.com/envoyproxy/go-control-plane/envoy/service/auth/v3"
	typev3 "github.com/envoyproxy/go-control-plane/envoy/type/v3"
	"google.golang.org/genproto/googleapis/rpc/code"

	"github.com/dyokto/omega-integrations/istio/internal/extauthz"
)

const client = "spiffe://cluster.local/ns/demo/sa/client"

func check(principal, method, path string) *authv3.CheckRequest {
	return &authv3.CheckRequest{Attributes: &authv3.AttributeContext{
		Source: &authv3.AttributeContext_Peer{Principal: principal},
		Request: &authv3.AttributeContext_Request{Http: &authv3.AttributeContext_HttpRequest{
			Method: method, Path: path, Host: "web.demo.svc.cluster.local",
		}},
	}}
}

func TestMap(t *testing.T) {
	evaluation, err := extauthz.Map(check(client, "GET", "/get?x=1"))
	if err != nil {
		t.Fatal(err)
	}
	if evaluation.Subject.Type != "Spiffe" || evaluation.Subject.ID != client {
		t.Fatalf("subject %+v", evaluation.Subject)
	}
	if evaluation.Action.Name != "GET" {
		t.Fatalf("action %+v", evaluation.Action)
	}
	if evaluation.Resource.Type != "HttpPath" || evaluation.Resource.ID != "/get" {
		t.Fatalf("resource %+v", evaluation.Resource)
	}
}

func TestMapRejects(t *testing.T) {
	for name, request := range map[string]*authv3.CheckRequest{
		"no peer":            check("", "GET", "/get"),
		"peer not SPIFFE":    check("web.demo.serviceaccount.identity", "GET", "/get"),
		"no method":          check(client, "", "/get"),
		"relative path":      check(client, "GET", "get"),
		"no attributes":      {},
		"spiffe ID with dot": check("spiffe://cluster.local/../x", "GET", "/get"),
	} {
		if _, err := extauthz.Map(request); err == nil {
			t.Errorf("%s: mapped, want an error", name)
		}
	}
}

func pdp(t *testing.T, status int, body string, seen *extauthz.Evaluation) *extauthz.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/access/v1/evaluation" || r.Method != http.MethodPost {
			t.Errorf("PDP called with %s %s", r.Method, r.URL.Path)
		}
		payload, _ := io.ReadAll(r.Body)
		if seen != nil {
			if err := json.Unmarshal(payload, seen); err != nil {
				t.Errorf("PDP request is not JSON: %v", err)
			}
		}
		w.WriteHeader(status)
		_, _ = io.WriteString(w, body)
	}))
	t.Cleanup(server.Close)
	return &extauthz.Server{
		EvaluationURL: server.URL + "/access/v1/evaluation",
		Client:        server.Client(),
		Timeout:       2 * time.Second,
	}
}

func TestCheck(t *testing.T) {
	cases := []struct {
		name      string
		principal string
		status    int
		body      string
		grpc      code.Code
		http      typev3.StatusCode
	}{
		{"allow", client, 200, `{"decision":true,"context":{"reasons":["p"]}}`, code.Code_OK, 0},
		{"deny", client, 200, `{"decision":false}`, code.Code_PERMISSION_DENIED, 403},
		{"no peer never reaches the PDP", "", 200, `{"decision":true}`,
			code.Code_PERMISSION_DENIED, 403},
		{"string decision", client, 200, `{"decision":"true"}`, code.Code_UNAVAILABLE, 503},
		{"missing decision", client, 200, `{}`, code.Code_UNAVAILABLE, 503},
		{"PDP error", client, 500, `{"decision":true}`, code.Code_UNAVAILABLE, 503},
		{"not JSON", client, 200, `true`, code.Code_UNAVAILABLE, 503},
		{"key in another case", client, 200, `{"Decision":true}`, code.Code_UNAVAILABLE, 503},
		{"repeated decision", client, 200, `{"decision":false,"decision":true}`,
			code.Code_UNAVAILABLE, 503},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			var seen extauthz.Evaluation
			server := pdp(t, c.status, c.body, &seen)
			response, err := server.Check(context.Background(), check(c.principal, "GET", "/get"))
			if err != nil {
				t.Fatal(err)
			}
			if got := code.Code(response.GetStatus().GetCode()); got != c.grpc {
				t.Fatalf("gRPC status %v, want %v", got, c.grpc)
			}
			if got := response.GetDeniedResponse().GetStatus().GetCode(); got != c.http {
				t.Fatalf("HTTP status %v, want %v", got, c.http)
			}
			if c.principal == "" && seen.Subject.ID != "" {
				t.Fatal("a request without a peer reached the PDP")
			}
			if c.principal != "" && seen.Subject.ID != c.principal {
				t.Fatalf("PDP saw subject %q", seen.Subject.ID)
			}
		})
	}
}

func TestCheckUnreachablePDP(t *testing.T) {
	server := &extauthz.Server{
		EvaluationURL: "http://127.0.0.1:1/access/v1/evaluation",
		Client:        http.DefaultClient,
		Timeout:       time.Second,
	}
	response, err := server.Check(context.Background(), check(client, "GET", "/get"))
	if err != nil {
		t.Fatal(err)
	}
	if code.Code(response.GetStatus().GetCode()) == code.Code_OK {
		t.Fatal("allowed while the PDP was unreachable")
	}
}

// FuzzDecision checks that only a JSON object whose decision is the boolean
// true is read as an allow.
func FuzzDecision(f *testing.F) {
	for _, seed := range []string{`{"decision":true}`, `{"decision":false}`, `{"decision":"true"}`,
		`{"decision":1}`, `{}`, `true`, `{"decision":true,"decision":false}`, ``} {
		f.Add([]byte(seed))
	}
	f.Fuzz(func(t *testing.T, payload []byte) {
		allowed, err := extauthz.Decision(payload)
		if !allowed {
			return
		}
		if err != nil {
			t.Fatal("allowed with an error")
		}
		var response map[string]json.RawMessage
		if json.Unmarshal(payload, &response) != nil || string(response["decision"]) != "true" {
			t.Fatalf("allowed %q", payload)
		}
	})
}
