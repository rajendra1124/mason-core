'use strict';
// Mason Core — OpenTelemetry tracing bootstrap
// Must be required BEFORE any other module (see server.js).
// Instruments HTTP requests and exports spans via OTLP gRPC.
// Set OTEL_EXPORTER_OTLP_ENDPOINT env var to point to Jaeger/Tempo.
//
// Default (disabled): if OTEL_EXPORTER_OTLP_ENDPOINT is not set, tracing
// is a no-op so the server starts cleanly with no extra dependencies.

const OTEL_ENDPOINT = process.env.OTEL_EXPORTER_OTLP_ENDPOINT;

if (!OTEL_ENDPOINT) {
  // No tracing backend configured — skip silently
  module.exports = { shutdown: async () => {} };
  return;
}

const { NodeSDK } = require('@opentelemetry/sdk-node');
const { getNodeAutoInstrumentations } = require('@opentelemetry/auto-instrumentations-node');
const { OTLPTraceExporter } = require('@opentelemetry/exporter-trace-otlp-grpc');
const { Resource } = require('@opentelemetry/resources');
const { SemanticResourceAttributes } = require('@opentelemetry/semantic-conventions');

const exporter = new OTLPTraceExporter({ url: OTEL_ENDPOINT });

const sdk = new NodeSDK({
  resource: new Resource({
    [SemanticResourceAttributes.SERVICE_NAME]: 'mason-core-webui',
    [SemanticResourceAttributes.SERVICE_VERSION]: '1.0.0',
    'mason.component': 'web-nf',
  }),
  traceExporter: exporter,
  instrumentations: [
    getNodeAutoInstrumentations({
      '@opentelemetry/instrumentation-fs': { enabled: false },
    }),
  ],
});

sdk.start();
console.log(`[mason-webui] OpenTelemetry tracing enabled → ${OTEL_ENDPOINT}`);

process.on('SIGTERM', () => sdk.shutdown());
module.exports = { sdk };
