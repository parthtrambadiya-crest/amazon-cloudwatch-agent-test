//go:build integration

// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT

package gpu_managed

import "github.com/aws/amazon-cloudwatch-agent-test/util/otelmetrics"

// filterByHostType returns only results whose resource hostTypeAttr matches (see hostTypeAttr's
// own comment for why this isn't host.type).
func filterByHostType(results []otelmetrics.MetricResult, instanceType string) []otelmetrics.MetricResult {
	var out []otelmetrics.MetricResult
	for _, r := range results {
		if r.Labels.Resource[hostTypeAttr] == instanceType {
			out = append(out, r)
		}
	}
	return out
}
