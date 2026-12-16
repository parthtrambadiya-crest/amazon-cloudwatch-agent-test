//go:build integration

// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT

package gpu_dra

import "github.com/aws/amazon-cloudwatch-agent-test/util/otelmetrics"

// The DRA cluster has a single multi-GPU node (gpu-multi, 2 GPUs).
var clusterHostTypes = []string{multiGpuNodePool}

// hostTypeAttr is used instead of the semconv host.type resource attribute: the deployed
// amazon-cloudwatch-agent image does not implement GKE host.type detection yet, even with it
// explicitly enabled in the collector config and with correct IAM/OAuth scope (confirmed directly on
// throwaway debug clusters -- the real agent logs zero trace for host.type, success or failure,
// while a vanilla otelcol-contrib build given the identical config/scope resolves it cleanly). Not
// an architectural GKE gap, just a release-version gap in amazon-cloudwatch-agent's own vendored
// resourcedetection fork -- worth re-checking once a build that includes it ships.
// cloud.google.com/gke-nodepool is set automatically by GKE itself
// on every node (confirmed reliably populated, unlike a custom label we'd have to maintain
// ourselves), so node pool name is what actually distinguishes nodes here, not a GCE machine-type
// string.
const hostTypeAttr = "k8s.node.label.cloud.google.com/gke-nodepool"

// DCGM metric definitions (same source names as the device-plugin gpu package).
var dcgmMetrics = []otelmetrics.MetricDefinition{
	{Name: "DCGM_FI_DEV_GPU_UTIL", MetricType: "gauge", Scope: otelmetrics.ScopePod, Unit: "%"},
	{Name: "DCGM_FI_DEV_MEM_COPY_UTIL", MetricType: "gauge", Scope: otelmetrics.ScopePod, Unit: "%"},
	{Name: "DCGM_FI_DEV_FB_USED", MetricType: "gauge", Scope: otelmetrics.ScopePod, Unit: "MiBy"},
	{Name: "DCGM_FI_DEV_GPU_TEMP", MetricType: "gauge", Scope: otelmetrics.ScopePod, Unit: "Cel"},
	{Name: "DCGM_FI_DEV_POWER_USAGE", MetricType: "gauge", Scope: otelmetrics.ScopePod, Unit: "W"},
	{Name: "DCGM_FI_DEV_FB_FREE", MetricType: "gauge", Scope: otelmetrics.ScopePod, Unit: "MiBy"},
}

func metricNames(defs []otelmetrics.MetricDefinition) []string {
	names := make([]string, len(defs))
	for i, d := range defs {
		names[i] = d.Name
	}
	return names
}

var dcgmMetricNamesList = metricNames(dcgmMetrics)
