//go:build integration

// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT

// Scope version test validates that the @instrumentation.@version label on
// DCGM metrics matches the GKE-managed dcgm-exporter pod's own image tag.
// Unlike the gpu package's own version of this test, the exporter here is
// GKE's own (namespace gke-managed-system, label
// app.kubernetes.io/name=gke-managed-dcgm-exporter), not the chart's.

package gpu_managed

import (
	"context"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestDCGMScopeVersion(t *testing.T) {
	t.Parallel()
	gt := getGroundTruth(t)

	dcgmVersion := imageTagFromPod(t, gt, "gke-managed-system",
		"app.kubernetes.io/name", "gke-managed-dcgm-exporter")
	require.NotEmpty(t, dcgmVersion,
		"could not determine GKE managed dcgm-exporter image tag from K8s API — is the pod running?")
	t.Logf("expected dcgm-exporter scope version = %s", dcgmVersion)

	results, err := queryCache.Get(context.Background(), "DCGM_FI_DEV_GPU_UTIL")
	require.NoError(t, err, "querying DCGM_FI_DEV_GPU_UTIL")
	require.NotEmpty(t, results, "DCGM_FI_DEV_GPU_UTIL not available (no GPU nodes?)")

	version, ok := results[0].Labels.Instrumentation["@version"]
	require.True(t, ok, "DCGM_FI_DEV_GPU_UTIL missing @instrumentation.@version")
	require.Equal(t, dcgmVersion, version,
		"DCGM scope version should match dcgm-exporter pod image tag (got %q, want %q)",
		version, dcgmVersion)
}
