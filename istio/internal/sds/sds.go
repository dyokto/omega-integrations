// Package sds serves the X.509-SVID and trust bundle that a SPIFFE Workload
// API (here, omega agent) hands to this process as Envoy Secret Discovery
// Service resources, so an Istio sidecar can use them as its mesh identity.
//
// Istio's istio-agent hands Envoy's SDS requests to an external SDS server
// when a socket exists under ./var/run/secrets/workload-spiffe-uds/, the
// mechanism Istio documents for SPIRE
// (https://istio.io/latest/docs/ops/integrations/spire/). omega agent speaks
// only the SPIFFE Workload API, so this package fills the gap.
package sds

import (
	"context"
	"errors"
	"fmt"
	"strconv"

	core "github.com/envoyproxy/go-control-plane/envoy/config/core/v3"
	tls "github.com/envoyproxy/go-control-plane/envoy/extensions/transport_sockets/tls/v3"
	"github.com/envoyproxy/go-control-plane/pkg/cache/types"
	cachev3 "github.com/envoyproxy/go-control-plane/pkg/cache/v3"
	resourcev3 "github.com/envoyproxy/go-control-plane/pkg/resource/v3"
	"github.com/spiffe/go-spiffe/v2/bundle/x509bundle"
	"github.com/spiffe/go-spiffe/v2/svid/x509svid"
)

// Resource names istio-agent asks an external SDS server for: the workload
// certificate and the root CA validation context.
const (
	CertificateName = "default"
	RootCAName      = "ROOTCA"
)

// NodeID is the single cache key every Envoy maps to. The bridge serves one
// pod, so every client gets the same identity.
const NodeID = "omega-sds"

// Hash maps every Envoy node to NodeID.
type Hash struct{}

// ID implements cachev3.NodeHash.
func (Hash) ID(*core.Node) string { return NodeID }

// Secrets builds the CertificateName and RootCAName secrets from an SVID and
// the bundle of its trust domain.
func Secrets(svid *x509svid.SVID, bundle *x509bundle.Bundle) ([]types.Resource, error) {
	if svid == nil {
		return nil, errors.New("sds: no X.509-SVID")
	}
	if bundle == nil {
		return nil, errors.New("sds: no X.509 bundle")
	}
	if bundle.TrustDomain() != svid.ID.TrustDomain() {
		return nil, fmt.Errorf("sds: bundle for %q does not match SVID trust domain %q",
			bundle.TrustDomain(), svid.ID.TrustDomain())
	}
	certificates, key, err := svid.Marshal()
	if err != nil {
		return nil, fmt.Errorf("sds: encode SVID: %w", err)
	}
	roots, err := bundle.Marshal()
	if err != nil {
		return nil, fmt.Errorf("sds: encode bundle: %w", err)
	}
	if len(roots) == 0 {
		return nil, errors.New("sds: empty X.509 bundle")
	}
	certificate := &tls.Secret{
		Name: CertificateName,
		Type: &tls.Secret_TlsCertificate{TlsCertificate: &tls.TlsCertificate{
			CertificateChain: inline(certificates),
			PrivateKey:       inline(key),
		}},
	}
	root := &tls.Secret{
		Name: RootCAName,
		Type: &tls.Secret_ValidationContext{ValidationContext: &tls.CertificateValidationContext{
			TrustedCa: inline(roots),
		}},
	}
	return []types.Resource{certificate, root}, nil
}

func inline(b []byte) *core.DataSource {
	return &core.DataSource{Specifier: &core.DataSource_InlineBytes{InlineBytes: b}}
}

// Source is the part of a Workload API X.509 source the bridge reads.
// *workloadapi.X509Source implements it.
type Source interface {
	x509svid.Source
	x509bundle.Source
	Updated() <-chan struct{}
}

// Publisher writes the current SVID and bundle into an SDS snapshot cache.
type Publisher struct {
	Cache   cachev3.SnapshotCache
	version uint64
}

// Publish reads the source once and replaces the snapshot. Each call gets a
// new version, so Envoy is pushed the rotated SVID.
func (p *Publisher) Publish(ctx context.Context, source Source) error {
	svid, err := source.GetX509SVID()
	if err != nil {
		return fmt.Errorf("sds: read X.509-SVID: %w", err)
	}
	bundle, err := source.GetX509BundleForTrustDomain(svid.ID.TrustDomain())
	if err != nil {
		return fmt.Errorf("sds: read X.509 bundle: %w", err)
	}
	resources, err := Secrets(svid, bundle)
	if err != nil {
		return err
	}
	p.version++
	snapshot, err := cachev3.NewSnapshot(strconv.FormatUint(p.version, 10),
		map[resourcev3.Type][]types.Resource{resourcev3.SecretType: resources})
	if err != nil {
		return fmt.Errorf("sds: build snapshot: %w", err)
	}
	return p.Cache.SetSnapshot(ctx, NodeID, snapshot)
}

// Run publishes the current SVID, then republishes on every update from the
// Workload API until ctx is done. A failed publish leaves the previous
// snapshot in place and is reported through onError.
func (p *Publisher) Run(ctx context.Context, source Source, onError func(error)) error {
	if err := p.Publish(ctx, source); err != nil {
		return err
	}
	updated := source.Updated()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-updated:
			if err := p.Publish(ctx, source); err != nil {
				onError(err)
			}
		}
	}
}
