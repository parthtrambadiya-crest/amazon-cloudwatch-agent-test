//go:build integration

// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT

package gpu_dra

import "github.com/aws/amazon-cloudwatch-agent-test/util/otelmetrics"

// The DRA cluster has a single multi-GPU node (n1-standard-4, 2 GPUs).
var clusterHostTypes = []string{multiGpuInstanceType}

// hostTypeAttr is used instead of the semconv host.type resource attribute: GKE's own `gcp`
// resourcedetection detector does not actually populate host.type, even with it explicitly enabled
// in the collector config (confirmed empirically -- a real CloudWatch metric for this cluster had
// no host.type attribute at all). The terraform sets this node label directly on the GPU node pool
// instead, and it promotes correctly like any other custom node label.
const hostTypeAttr = "k8s.node.label.ci-test.example.com/host-type"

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
