// Command omega-ext-authz is an Envoy ext_authz v3 gRPC server that asks
// Omega's AuthZEN PDP whether the mTLS peer of a request may make it. Istio
// calls it for an AuthorizationPolicy with action CUSTOM.
package main

import (
	"context"
	"flag"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	authv3 "github.com/envoyproxy/go-control-plane/envoy/service/auth/v3"
	"google.golang.org/grpc"
	"google.golang.org/grpc/health"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"

	"github.com/dyokto/omega-integrations/istio/internal/extauthz"
)

func main() {
	if err := run(); err != nil {
		slog.Error("omega-ext-authz", "error", err)
		os.Exit(1)
	}
}

func run() error {
	listen := flag.String("listen", ":9191", "address to serve ext_authz gRPC on")
	evaluationURL := flag.String("evaluation-url",
		"http://omega-server.omega.svc:8080/access/v1/evaluation",
		"AuthZEN access evaluation endpoint of the PDP")
	timeout := flag.Duration("timeout", 2*time.Second, "per-check PDP timeout")
	flag.Parse()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	listener, err := net.Listen("tcp", *listen)
	if err != nil {
		return fmt.Errorf("listen on %s: %w", *listen, err)
	}
	server := grpc.NewServer()
	authv3.RegisterAuthorizationServer(server, &extauthz.Server{
		EvaluationURL: *evaluationURL,
		Client:        &http.Client{Timeout: *timeout},
		Timeout:       *timeout,
	})
	healthpb.RegisterHealthServer(server, health.NewServer())
	go func() {
		<-ctx.Done()
		server.GracefulStop()
	}()
	slog.Info("serving ext_authz", "listen", *listen, "pdp", *evaluationURL)
	return server.Serve(listener)
}
