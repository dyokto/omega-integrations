// Command omega-sds serves the pod's X.509-SVID from omega agent to the Istio
// sidecar over Envoy SDS. It runs as a container in the workload's pod: omega
// agent attests the pod by this process, and istio-agent finds the SDS socket
// under ./var/run/secrets/workload-spiffe-uds/.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"syscall"

	secretservice "github.com/envoyproxy/go-control-plane/envoy/service/secret/v3"
	cachev3 "github.com/envoyproxy/go-control-plane/pkg/cache/v3"
	serverv3 "github.com/envoyproxy/go-control-plane/pkg/server/v3"
	"github.com/spiffe/go-spiffe/v2/workloadapi"
	"google.golang.org/grpc"

	"github.com/dyokto/omega-integrations/istio/internal/sds"
)

func main() {
	if err := run(); err != nil {
		slog.Error("omega-sds", "error", err)
		os.Exit(1)
	}
}

func run() error {
	workloadAPI := flag.String("workload-api-addr", "unix:///spiffe-workload-api/agent.sock",
		"SPIFFE Workload API address of omega agent")
	listen := flag.String("listen", "/var/run/secrets/workload-spiffe-uds/omega.sock",
		"Unix socket to serve Envoy SDS on")
	flag.Parse()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	source, err := workloadapi.NewX509Source(ctx,
		workloadapi.WithClientOptions(workloadapi.WithAddr(*workloadAPI)))
	if err != nil {
		return fmt.Errorf("connect to the Workload API at %s: %w", *workloadAPI, err)
	}
	defer source.Close()

	cache := cachev3.NewSnapshotCache(false, sds.Hash{}, nil)
	publisher := &sds.Publisher{Cache: cache}
	if err := publisher.Publish(ctx, source); err != nil {
		return err
	}
	listener, err := listenUnix(*listen)
	if err != nil {
		return err
	}
	server := grpc.NewServer()
	secretservice.RegisterSecretDiscoveryServiceServer(server, serverv3.NewServer(ctx, cache, nil))
	go func() {
		<-ctx.Done()
		server.GracefulStop()
	}()
	go func() {
		onError := func(err error) { slog.Error("publish rotated SVID", "error", err) }
		if err := publisher.Run(ctx, source, onError); err != nil {
			slog.Error("watch the Workload API", "error", err)
			stop()
		}
	}()
	svid, err := source.GetX509SVID()
	if err == nil {
		slog.Info("serving SDS", "socket", *listen, "spiffe_id", svid.ID.String())
	}
	return server.Serve(listener)
}

// listenUnix replaces a stale socket left by a previous run of the container
// and makes the new one usable only by this UID, which must be the sidecar's.
func listenUnix(path string) (net.Listener, error) {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("remove stale socket %s: %w", path, err)
	}
	listener, err := net.Listen("unix", path)
	if err != nil {
		return nil, fmt.Errorf("listen on %s: %w", path, err)
	}
	if err := os.Chmod(path, 0o600); err != nil {
		_ = listener.Close()
		return nil, fmt.Errorf("chmod %s: %w", path, err)
	}
	return listener, nil
}
