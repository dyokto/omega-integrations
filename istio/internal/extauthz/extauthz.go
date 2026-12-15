// Package extauthz answers Envoy ext_authz v3 gRPC checks by asking an
// OpenID AuthZEN 1.0 PDP (Omega) whether the mTLS peer may make the request.
//
// The subject is the SPIFFE ID that Envoy verified on the downstream
// connection (AttributeContext.Peer.principal, the URI SAN of the peer's
// X.509-SVID in an Istio mesh). Nothing in the request headers is trusted as
// identity. Anything that cannot be mapped or decided is a deny.
package extauthz

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"time"

	authv3 "github.com/envoyproxy/go-control-plane/envoy/service/auth/v3"
	typev3 "github.com/envoyproxy/go-control-plane/envoy/type/v3"
	"github.com/spiffe/go-spiffe/v2/spiffeid"
	"google.golang.org/genproto/googleapis/rpc/code"
	"google.golang.org/genproto/googleapis/rpc/status"
)

// SubjectType is the AuthZEN subject type for a workload. Omega maps it to
// the Cedar entity type Spiffe, as in principal == Spiffe::"spiffe://...".
const SubjectType = "Spiffe"

// ResourceType is the AuthZEN resource type for the request path.
const ResourceType = "HttpPath"

// responseBytesMax bounds how much of a PDP response is read.
const responseBytesMax = 64 << 10

// Entity is an AuthZEN 1.0 subject or resource (§5.1, §5.2).
type Entity struct {
	Type       string         `json:"type"`
	ID         string         `json:"id"`
	Properties map[string]any `json:"properties,omitempty"`
}

// Action is an AuthZEN 1.0 action (§5.3).
type Action struct {
	Name string `json:"name"`
}

// Evaluation is an AuthZEN 1.0 access evaluation request (§6.1).
type Evaluation struct {
	Subject  Entity `json:"subject"`
	Action   Action `json:"action"`
	Resource Entity `json:"resource"`
}

// Server implements the Envoy Authorization service.
type Server struct {
	authv3.UnimplementedAuthorizationServer

	// EvaluationURL is the PDP's access evaluation endpoint, e.g.
	// http://omega-server.omega:8080/access/v1/evaluation.
	EvaluationURL string
	Client        *http.Client
	Timeout       time.Duration
}

// Check maps the request, asks the PDP and turns the decision into an
// ext_authz response: OK on true, 403 on false, 503 when the PDP cannot be
// asked or answers with anything but a boolean decision.
func (s *Server) Check(ctx context.Context, request *authv3.CheckRequest) (*authv3.CheckResponse, error) {
	evaluation, err := Map(request)
	if err != nil {
		slog.Info("decision", "decision", "deny", "reason", err.Error())
		return deny(code.Code_PERMISSION_DENIED, typev3.StatusCode_Forbidden, err.Error()), nil
	}
	allowed, err := s.evaluate(ctx, evaluation)
	if err != nil {
		slog.Warn("decision", "decision", "deny", "subject", evaluation.Subject.ID,
			"reason", "pdp unavailable", "error", err)
		return deny(code.Code_UNAVAILABLE, typev3.StatusCode_ServiceUnavailable, "pdp unavailable"), nil
	}
	slog.Info("decision", "allowed", allowed, "subject", evaluation.Subject.ID,
		"action", evaluation.Action.Name, "resource", evaluation.Resource.ID)
	if !allowed {
		return deny(code.Code_PERMISSION_DENIED, typev3.StatusCode_Forbidden, "denied by policy"), nil
	}
	return &authv3.CheckResponse{Status: &status.Status{Code: int32(code.Code_OK)}}, nil
}

// Map builds the AuthZEN evaluation for an ext_authz check.
func Map(request *authv3.CheckRequest) (Evaluation, error) {
	attributes := request.GetAttributes()
	principal := attributes.GetSource().GetPrincipal()
	if principal == "" {
		return Evaluation{}, errors.New("no authenticated peer")
	}
	id, err := spiffeid.FromString(principal)
	if err != nil {
		return Evaluation{}, fmt.Errorf("peer principal is not a SPIFFE ID: %w", err)
	}
	httpRequest := attributes.GetRequest().GetHttp()
	method := httpRequest.GetMethod()
	if method == "" {
		return Evaluation{}, errors.New("no HTTP method")
	}
	path, _, _ := strings.Cut(httpRequest.GetPath(), "?")
	path, _, _ = strings.Cut(path, "#")
	if !strings.HasPrefix(path, "/") {
		return Evaluation{}, errors.New("path is not absolute")
	}
	return Evaluation{
		Subject: Entity{Type: SubjectType, ID: id.String()},
		Action:  Action{Name: method},
		Resource: Entity{Type: ResourceType, ID: path,
			Properties: map[string]any{"host": httpRequest.GetHost()}},
	}, nil
}

func (s *Server) evaluate(ctx context.Context, evaluation Evaluation) (bool, error) {
	body, err := json.Marshal(evaluation)
	if err != nil {
		return false, err
	}
	ctx, cancel := context.WithTimeout(ctx, s.Timeout)
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, s.EvaluationURL,
		bytes.NewReader(body))
	if err != nil {
		return false, err
	}
	request.Header.Set("Content-Type", "application/json")
	response, err := s.Client.Do(request)
	if err != nil {
		return false, err
	}
	defer func() { _ = response.Body.Close() }()
	if response.StatusCode != http.StatusOK {
		return false, fmt.Errorf("pdp answered %d", response.StatusCode)
	}
	payload, err := io.ReadAll(io.LimitReader(response.Body, responseBytesMax+1))
	if err != nil {
		return false, err
	}
	if len(payload) > responseBytesMax {
		return false, errors.New("pdp response too large")
	}
	return Decision(payload)
}

// Decision reads the decision of an AuthZEN 1.0 response (§6.2). The
// response must be one JSON object with exactly one member named "decision"
// (case-sensitive, unlike encoding/json's field matching) holding a boolean.
// Anything else is an error, never an allow.
func Decision(payload []byte) (bool, error) {
	decoder := json.NewDecoder(bytes.NewReader(payload))
	if token, err := decoder.Token(); err != nil || token != json.Delim('{') {
		return false, errors.New("pdp response is not a JSON object")
	}
	var decision json.RawMessage
	for decoder.More() {
		token, err := decoder.Token()
		if err != nil {
			return false, fmt.Errorf("pdp response: %w", err)
		}
		var value json.RawMessage
		if err := decoder.Decode(&value); err != nil {
			return false, fmt.Errorf("pdp response: %w", err)
		}
		if token != "decision" {
			continue
		}
		if decision != nil {
			return false, errors.New("pdp response repeats decision")
		}
		decision = value
	}
	if _, err := decoder.Token(); err != nil {
		return false, fmt.Errorf("pdp response: %w", err)
	}
	if _, err := decoder.Token(); !errors.Is(err, io.EOF) {
		return false, errors.New("pdp response has trailing data")
	}
	switch string(decision) {
	case "true":
		return true, nil
	case "false":
		return false, nil
	default:
		return false, errors.New("pdp response has no boolean decision")
	}
}

func deny(grpcCode code.Code, httpCode typev3.StatusCode, reason string) *authv3.CheckResponse {
	return &authv3.CheckResponse{
		Status: &status.Status{Code: int32(grpcCode), Message: reason},
		HttpResponse: &authv3.CheckResponse_DeniedResponse{DeniedResponse: &authv3.DeniedHttpResponse{
			Status: &typev3.HttpStatus{Code: httpCode},
			Body:   reason + "\n",
		}},
	}
}
