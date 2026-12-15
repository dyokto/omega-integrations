package sds_test

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net"
	"net/url"
	"path/filepath"
	"sync"
	"testing"
	"time"

	core "github.com/envoyproxy/go-control-plane/envoy/config/core/v3"
	tls "github.com/envoyproxy/go-control-plane/envoy/extensions/transport_sockets/tls/v3"
	discovery "github.com/envoyproxy/go-control-plane/envoy/service/discovery/v3"
	secretservice "github.com/envoyproxy/go-control-plane/envoy/service/secret/v3"
	cachev3 "github.com/envoyproxy/go-control-plane/pkg/cache/v3"
	resourcev3 "github.com/envoyproxy/go-control-plane/pkg/resource/v3"
	serverv3 "github.com/envoyproxy/go-control-plane/pkg/server/v3"
	"github.com/spiffe/go-spiffe/v2/bundle/x509bundle"
	"github.com/spiffe/go-spiffe/v2/spiffeid"
	"github.com/spiffe/go-spiffe/v2/svid/x509svid"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"

	"github.com/dyokto/omega-integrations/istio/internal/sds"
)

type authority struct {
	td   spiffeid.TrustDomain
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
}

func newAuthority(t *testing.T, td string) *authority {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "test root"},
		NotBefore:             time.Now().Add(-time.Minute),
		NotAfter:              time.Now().Add(time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return &authority{td: spiffeid.RequireTrustDomainFromString(td), cert: cert, key: key}
}

func (a *authority) issue(t *testing.T, id string, serial int64) *x509svid.SVID {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	uri, err := url.Parse(id)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(serial),
		NotBefore:    time.Now().Add(-time.Minute),
		NotAfter:     time.Now().Add(30 * time.Minute),
		URIs:         []*url.URL{uri},
		KeyUsage:     x509.KeyUsageDigitalSignature,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, a.cert, &key.PublicKey, a.key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	svid, err := x509svid.Parse(
		pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}),
		pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER}))
	if err != nil {
		t.Fatal(err)
	}
	return svid
}

func (a *authority) bundle() *x509bundle.Bundle {
	return x509bundle.FromX509Authorities(a.td, []*x509.Certificate{a.cert})
}

type fakeSource struct {
	mu      sync.Mutex
	svid    *x509svid.SVID
	bundles *x509bundle.Set
	updated chan struct{}
}

func (s *fakeSource) GetX509SVID() (*x509svid.SVID, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.svid, nil
}

func (s *fakeSource) GetX509BundleForTrustDomain(td spiffeid.TrustDomain) (*x509bundle.Bundle, error) {
	return s.bundles.GetX509BundleForTrustDomain(td)
}

func (s *fakeSource) Updated() <-chan struct{} { return s.updated }

func (s *fakeSource) rotate(svid *x509svid.SVID) {
	s.mu.Lock()
	s.svid = svid
	s.mu.Unlock()
	s.updated <- struct{}{}
}

const workloadID = "spiffe://cluster.local/ns/demo/sa/web"

func TestSecretsRejectsForeignBundle(t *testing.T) {
	local := newAuthority(t, "cluster.local")
	foreign := newAuthority(t, "other.example")
	if _, err := sds.Secrets(local.issue(t, workloadID, 2), foreign.bundle()); err == nil {
		t.Fatal("Secrets accepted a bundle of another trust domain")
	}
	if _, err := sds.Secrets(nil, local.bundle()); err == nil {
		t.Fatal("Secrets accepted a nil SVID")
	}
	if _, err := sds.Secrets(local.issue(t, workloadID, 3), nil); err == nil {
		t.Fatal("Secrets accepted a nil bundle")
	}
}

// TestStreamServesAndRotates drives the bridge over a real Unix socket with
// the SDS client Envoy uses, and checks that a rotation is pushed.
func TestStreamServesAndRotates(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	ca := newAuthority(t, "cluster.local")
	source := &fakeSource{
		svid:    ca.issue(t, workloadID, 10),
		bundles: x509bundle.NewSet(ca.bundle()),
		updated: make(chan struct{}),
	}
	cache := cachev3.NewSnapshotCache(false, sds.Hash{}, nil)
	publisher := &sds.Publisher{Cache: cache}
	go func() { _ = publisher.Run(ctx, source, func(err error) { t.Error(err) }) }()

	socket := filepath.Join(t.TempDir(), "sds.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	server := grpc.NewServer()
	secretservice.RegisterSecretDiscoveryServiceServer(server, serverv3.NewServer(ctx, cache, nil))
	go func() { _ = server.Serve(listener) }()
	defer server.Stop()

	conn, err := grpc.NewClient("unix://"+socket,
		grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = conn.Close() }()
	stream, err := secretservice.NewSecretDiscoveryServiceClient(conn).StreamSecrets(ctx)
	if err != nil {
		t.Fatal(err)
	}
	request := &discovery.DiscoveryRequest{
		Node:          &core.Node{Id: "sidecar~10.0.0.1~web.demo~demo.svc.cluster.local"},
		TypeUrl:       resourcev3.SecretType,
		ResourceNames: []string{sds.CertificateName, sds.RootCAName},
	}
	if err := stream.Send(request); err != nil {
		t.Fatal(err)
	}
	first := receiveSecrets(t, stream)
	assertCertificate(t, first[sds.CertificateName], 10)
	assertRoot(t, first[sds.RootCAName], ca.cert)

	// ACK, then rotate: the next response must carry the new leaf.
	request.VersionInfo = first[""].GetName()
	request.ResponseNonce = first["nonce"].GetName()
	if err := stream.Send(request); err != nil {
		t.Fatal(err)
	}
	source.rotate(ca.issue(t, workloadID, 11))
	second := receiveSecrets(t, stream)
	assertCertificate(t, second[sds.CertificateName], 11)
}

// receiveSecrets returns the secrets of one response by name. The version and
// nonce ride along under "" and "nonce" so the caller can ACK.
func receiveSecrets(t *testing.T, stream secretservice.SecretDiscoveryService_StreamSecretsClient) map[string]*tls.Secret {
	t.Helper()
	response, err := stream.Recv()
	if err != nil {
		t.Fatal(err)
	}
	secrets := map[string]*tls.Secret{
		"":      {Name: response.GetVersionInfo()},
		"nonce": {Name: response.GetNonce()},
	}
	for _, resource := range response.GetResources() {
		secret := &tls.Secret{}
		if err := resource.UnmarshalTo(secret); err != nil {
			t.Fatal(err)
		}
		secrets[secret.GetName()] = secret
	}
	return secrets
}

func assertCertificate(t *testing.T, secret *tls.Secret, serial int64) {
	t.Helper()
	if secret == nil {
		t.Fatal("no workload certificate secret")
	}
	certificate := secret.GetTlsCertificate()
	svid, err := x509svid.Parse(certificate.GetCertificateChain().GetInlineBytes(),
		certificate.GetPrivateKey().GetInlineBytes())
	if err != nil {
		t.Fatalf("served certificate and key do not form an SVID: %v", err)
	}
	if svid.ID.String() != workloadID {
		t.Fatalf("served SPIFFE ID %s, want %s", svid.ID, workloadID)
	}
	if got := svid.Certificates[0].SerialNumber.Int64(); got != serial {
		t.Fatalf("served leaf serial %d, want %d", got, serial)
	}
}

func assertRoot(t *testing.T, secret *tls.Secret, root *x509.Certificate) {
	t.Helper()
	if secret == nil {
		t.Fatal("no ROOTCA secret")
	}
	block, _ := pem.Decode(secret.GetValidationContext().GetTrustedCa().GetInlineBytes())
	if block == nil {
		t.Fatal("ROOTCA holds no PEM certificate")
	}
	if !root.Equal(mustParse(t, block.Bytes)) {
		t.Fatal("ROOTCA is not the trust domain's root")
	}
}

func mustParse(t *testing.T, der []byte) *x509.Certificate {
	t.Helper()
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return cert
}
