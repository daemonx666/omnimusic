package app

import (
	"net/http"
	"sync"

	"github.com/daemonx666/omnimusic/internal/metadata"
	"github.com/nsgo-dev/nsgo/systemproxy"
)

// Keep the connection pool across manual and automatic lookups.
var metadataTransport = sync.OnceValue(func() http.RoundTripper {
	return metadata.NewTransport(systemproxy.ForRequest)
})
