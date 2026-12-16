// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT

module "common" {
  source = "../../common"
}

#####################################################################
# GKE cluster (its OIDC issuer is what AWS trusts for cross-cloud web-identity)
#####################################################################
# GKE always serves the cluster's OIDC discovery document and projects service-account
# tokens; there is no issuer opt-in flag to set.
resource "google_container_cluster" "cwagent" {
  name = "cwa-gke-integ-${module.common.testing_id}"
  # standard only: regional (local.gcp_region, e.g. "us-east1"), not zonal. The resourcedetection gcp
  # provider is documented to set cloud.region only for regional GKE clusters, cloud.availability_zone
  # only for zonal ones -- confirmed directly from the agent's own resourcedetection log on a real run
  # of the attr_limit suite (which made the identical zonal->regional change first; see
  # terraform/gcp/gke's attr_limit locals on convert-gke-filters-attrlimit-to-helm). A regional
  # cluster's control plane is also replicated across the region's zones, unlike a zonal cluster's
  # single control plane -- worth re-checking TestControlPlaneSingleInstance's result here, since it
  # was confirmed as exactly 1 instance on a zonal cluster and may not hold on a regional one.
  # node_locations pins actual node placement to the single zone var.gcp_zone regardless, so this
  # doesn't change node count.
  location       = local.is_standard ? local.gcp_region : var.gcp_zone
  node_locations = local.is_standard ? [var.gcp_zone] : null
  # gpu_dra needs GKE 1.35+ (Standard mode) for DRA support; pinned here only when the caller hasn't
  # already chosen a version, so an explicit var.kubernetes_version always wins.
  min_master_version = local.is_gpu_dra && var.kubernetes_version == null ? "1.35" : var.kubernetes_version
  network            = var.gcp_network_name
  subnetwork         = var.gcp_subnetwork_name

  initial_node_count = var.gke_node_count

  # The google provider defaults this to true, which would make terraform destroy fail.
  deletion_protection = false

  # Terraform drives the cluster over the public API server, so restrict it to the runner that created it.
  # runner_ip is required, so there is no path where this silently ends up open to all.
  master_authorized_networks_config {
    cidr_blocks {
      cidr_block = var.runner_ip
    }
  }

  node_config {
    machine_type = var.gke_node_machine_type
    disk_size_gb = 50
    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]

    # The standard suite pins its test workloads to this label, as the EKS stack does with its node
    # group (the EKS value is "blue"), and the tests read it back as a custom node label.
    labels = local.is_standard ? { "ci-test.example.com/node-color" = "blue" } : {}
  }
}

#####################################################################
# AWS IAM: trust GKE OIDC issuer for cross-cloud federation
#####################################################################
locals {
  # GKE serves the issuer at this deterministic URL; the cluster resource does not export it
  # as an attribute. Referencing the resource's name/location makes everything derived from
  # this URL wait for the cluster, so the discovery endpoint is live before it is read.
  gke_oidc_issuer_url = "https://container.googleapis.com/v1/projects/${var.gcp_project}/locations/${google_container_cluster.cwagent.location}/clusters/${google_container_cluster.cwagent.name}"
}

data "tls_certificate" "gke_oidc" {
  url = local.gke_oidc_issuer_url
}

resource "aws_iam_openid_connect_provider" "gke" {
  url             = local.gke_oidc_issuer_url
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.gke_oidc.certificates[0].sha1_fingerprint]
}

locals {
  gke_oidc_issuer_host = replace(local.gke_oidc_issuer_url, "https://", "")
  namespace            = "amazon-cloudwatch"
  service_account_name = "cloudwatch-agent"
  cwagent_role_name    = "cwa-gke-integ-role-${module.common.testing_id}"
}

data "aws_iam_policy_document" "cwagent_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.gke.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.gke_oidc_issuer_host}:sub"
      values   = ["system:serviceaccount:${local.namespace}:${local.service_account_name}"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.gke_oidc_issuer_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }

}

resource "aws_iam_role" "cwagent" {
  name               = local.cwagent_role_name
  assume_role_policy = data.aws_iam_policy_document.cwagent_assume_role.json
}

# The agent's own writes come from the same AWS-managed policy customers are told to use, so a green run
# also proves that documented policy is sufficient over the GKE projected-token path.
resource "aws_iam_role_policy_attachment" "cwagent_server_policy" {
  role       = aws_iam_role.cwagent.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

# No inline policy: the GKE test binary runs on the runner under its own credentials, so this role needs
# agent writes only -- and CloudWatchAgentServerPolicy alone covers them, OTLP traces included.

#####################################################################
# ECR pull secret: GKE nodes cannot pull the integration-test image from
# private ECR on their own, and the chart has no imagePullSecrets value.
#####################################################################
# The 12h auth token is fetched here with the runner's AWS credentials rather
# than passed in as a variable, which cannot survive the workflow's shell quoting.
# The integration-test image is published to us-west-2 only, while the job's
# CloudWatch region may differ -- pin the registry host to the ECR region.
locals {
  cwagent_image_repo = replace(var.cwagent_image_repo, "/\\.ecr\\.[a-z0-9-]+\\./", ".ecr.${var.ecr_region}.")
}

data "aws_ecr_authorization_token" "ecr" {
  provider = aws.ecr
}

resource "kubernetes_namespace" "cwagent" {
  metadata {
    name = local.namespace
  }
}

resource "kubernetes_secret" "ecr_pull" {
  metadata {
    name      = "ecr-pull-secret"
    namespace = kubernetes_namespace.cwagent.metadata[0].name
  }
  type = "kubernetes.io/dockerconfigjson"
  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (split("/", local.cwagent_image_repo)[0]) = {
          auth = data.aws_ecr_authorization_token.ecr.authorization_token
        }
      }
    })
  }
}

#####################################################################
# Kubeconfig for the kubectl steps below
#####################################################################
# GKE has no ready-made kubeconfig attribute, so build a static one from the cluster
# endpoint and the caller's ADC bearer token (valid ~1h, longer than a run) -- kubectl
# then needs no gcloud auth plugin on the machine running terraform.
resource "local_sensitive_file" "kubeconfig" {
  content = yamlencode({
    apiVersion = "v1"
    kind       = "Config"
    clusters = [{
      name = google_container_cluster.cwagent.name
      cluster = {
        server                       = "https://${google_container_cluster.cwagent.endpoint}"
        "certificate-authority-data" = google_container_cluster.cwagent.master_auth[0].cluster_ca_certificate
      }
    }]
    users = [{
      name = "terraform"
      user = {
        token = data.google_client_config.current.access_token
      }
    }]
    contexts = [{
      name = google_container_cluster.cwagent.name
      context = {
        cluster = google_container_cluster.cwagent.name
        user    = "terraform"
      }
    }]
    "current-context" = google_container_cluster.cwagent.name
  })
  filename        = "${path.module}/kubeconfig"
  file_permission = "0600"
}

#####################################################################
# Helm chart install
#####################################################################
locals {
  kubectl = "kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n ${local.namespace}"

  # ---- Which test suite this run is for -------------------------------------------------------
  # The same stack serves every GKE suite. var.test_dir selects the suite, and the flags below switch
  # the optional resources on or off with `count`.
  #   test_dir = ./test/gcp/gke             OTLP: default:otel agent plus a load generator
  #   test_dir = ./test/gcp/gke/standard    OTel Container Insights checked in depth, with test workloads
  #   test_dir = ./test/gcp/gke/gpu_filters otelFilters on a multi-GPU node, DCGM metrics
  #   test_dir = ./test/gcp/gke/gpu         DCGM metrics on an idle single-GPU node and a busy multi-GPU node
  #   test_dir = ./test/gcp/gke/gpu_dra     DCGM metrics with GPUs allocated via Dynamic Resource Allocation
  #   test_dir = ./test/gcp/gke/gpu_managed DCGM metrics via GKE's own auto-managed driver + device plugin
  is_standard    = var.test_dir == "./test/gcp/gke/standard"
  is_gpu_filters = var.test_dir == "./test/gcp/gke/gpu_filters"
  is_gpu         = var.test_dir == "./test/gcp/gke/gpu"
  is_gpu_dra     = var.test_dir == "./test/gcp/gke/gpu_dra"
  is_gpu_managed = var.test_dir == "./test/gcp/gke/gpu_managed"

  # All three self-managed-driver GPU suites need the multi-GPU node pool. Only gpu_filters and gpu
  # additionally need the device plugin -- gpu_dra replaces it with the DRA driver, a different chart
  # entirely (helm_release.nvidia_dra_driver). gpu_managed is deliberately NOT part of this group: it
  # uses GKE's own auto-managed driver/device-plugin/dcgm-exporter instead of any of our own
  # self-installed machinery, on its own separate node pool (google_container_node_pool.gpu_managed).
  gpu_suite           = local.is_gpu_filters || local.is_gpu || local.is_gpu_dra
  needs_device_plugin = local.is_gpu_filters || local.is_gpu

  # All three GPU suites use gpu-driver-version=disabled (a hard requirement for gpu_dra; kept uniform
  # for gpu_filters/gpu too, since GKE's auto-managed mode (DEFAULT/LATEST) bundles driver-install and
  # device-plugin into the same pod -- confirmed no way to get the driver installed that way while still
  # keeping our own chart's device-plugin/dcgm-exporter in the test path). Driver install is instead done
  # via null_resource.nvidia_driver_installer, which runs GKE's own real driver-installation tool
  # (cos-gpu-installer) directly, rather than relying on GKE's bundled wrapper (which only runs that tool
  # when gke-no-default-nvidia-gpu-device-plugin is unset).
  gke_driver_version = "INSTALLATION_DISABLED"

  # One gpu-burn pod per namespace, each with 1 of the GPU node's 2 GPUs -- both GPUs claimed, none
  # idle (EKS's original 4-GPU design left 2 GPUs genuinely idle as extra coverage; dropped along with
  # the accelerator count, see gke_gpu_accelerator_count's own comment). otelFilters.namespaces.exclude
  # has gpu-drop, so the chart keeps the gpu-drop GPU's metrics and removes their pod, namespace and
  # container.
  gpu_burn_namespaces = local.is_gpu_filters ? ["gpu-keep", "gpu-drop"] : []

  # The region var.gcp_zone (e.g. "us-east1-c") belongs to, by GCP's own <region>-<letter> zone-naming
  # convention -- same derivation as the Go regionFromZone() helper in the test code. Used only to make
  # the standard suite's cluster regional (see google_container_cluster.cwagent's own comment above).
  gcp_region = replace(var.gcp_zone, "/-[a-z]$/", "")

  # Must match serviceName in test/gcp/gke/gke_test.go -- the test derives the expected log stream
  # and the trace query filter from it.
  load_gen_service_name     = "gke-otlp-test-service"
  load_gen_duration_seconds = 180

  # The chart's pinned operator version (manager.image.tag=3.8.1) mounts the DcgmExporter ConfigMap
  # straight at /etc/dcgm-exporter, which the image tag's own dcgm-exporter binary (4.9.0+) also
  # auto-loads a config.yaml from at startup -- the two collide and the container crashes with "read
  # config file ... no such file or directory" (confirmed: run 49538031132, 2026-12-15, CrashLoopBackOff
  # on both dcgm-exporter pods). Fixed in operator v3.9.0 (aws/amazon-cloudwatch-agent-operator#447,
  # 2026-11-17), which mounts the ConfigMap in its own subdirectory instead. Scoped to the GPU suites
  # only, to limit blast radius -- not yet confirmed this bump has no side effects on the suites
  # (standard/filters/attr_limit) already passing with 3.8.1.
  gpu_operator_image_tag_override = { "manager.image.tag" = "3.9.0" }

  # dcgm-exporter needs the same NVML/driver visibility fix as helm_release.nvidia_device_plugin's
  # own nvidiaDriverRoot -- GKE's own device-plugin model only mounts the driver automatically under
  # gpu-driver-version=default/latest, not disabled (confirmed: run 49561784344, 2026-12-15,
  # dcgm-exporter CrashLoopBackOff with "Cannot init NVML library; err: ERROR_LIBRARY_NOT_FOUND").
  # Needs the chart-fork fix (AniketK-Crest/helm-charts@feat/gcp-host-type, commit bdccc9b1)
  # exposing dcgmExporter.nvidiaDriverRoot/nvidiaDriverRootContainerPath for this. privileged is set
  # for the same reason as the device-plugin's own securityContext override -- the chart's default
  # (SYS_ADMIN capability only) isn't enough to actually read /dev/nvidia* without the NVIDIA
  # Container Toolkit's own CDI-based device injection, which isn't present here either.
  gpu_dcgm_driver_override = {
    "dcgmExporter.nvidiaDriverRoot"           = "/home/kubernetes/bin/nvidia"
    "dcgmExporter.securityContext.privileged" = "true"
  }

  # Chart values that differ per suite, keyed by test_dir, merged over the common values below.
  # Application Signals and container logs stay off for every suite: Application Signals has no GKE
  # support in the chart, and the chart's fluent-bit has no GKE web-identity wiring.
  suite_helm_values = {
    "./test/gcp/gke" = {
      "agent.config"                  = "default:otel"
      "otelContainerInsights.enabled" = "false"
    }
    "./test/gcp/gke/standard" = {
      "otelContainerInsights.enabled"      = "true"
      "otelContainerInsights.logs.enabled" = "true"
    }
    "./test/gcp/gke/gpu_filters" = merge(
      { "otelContainerInsights.enabled" = "true" },
      local.gpu_operator_image_tag_override,
      local.gpu_dcgm_driver_override,
    )
    "./test/gcp/gke/gpu" = merge(
      { "otelContainerInsights.enabled" = "true" },
      local.gpu_operator_image_tag_override,
      local.gpu_dcgm_driver_override,
    )
    "./test/gcp/gke/gpu_dra" = merge(
      { "otelContainerInsights.enabled" = "true" },
      local.gpu_operator_image_tag_override,
      local.gpu_dcgm_driver_override,
    )
    # No operator-tag/dcgm-driver-root overrides here: those exist only to work around our own
    # self-managed driver install, which gpu_managed doesn't use at all.
    "./test/gcp/gke/gpu_managed" = {
      "otelContainerInsights.enabled" = "true"
    }
  }

  # Final chart values, in increasing priority: common values, then the suite's values, then
  # var.helm_set_values (anything passed on the command line wins).
  helm_values = merge(
    {
      "clusterName"                = google_container_cluster.cwagent.name
      "region"                     = var.region
      "k8sMode"                    = "GKE"
      "roleArn"                    = aws_iam_role.cwagent.arn
      "applicationSignals.enabled" = "false"
      "containerInsights.enabled"  = "false"
      "containerLogs.enabled"      = "false"
    },
    local.suite_helm_values[var.test_dir],
    var.helm_set_values,
  )
}

data "external" "clone_helm_chart" {
  program = ["bash", "-c", <<-EOT
    rm -rf ./helm-charts
    git clone -b ${var.helm_chart_branch} ${var.helm_chart_repo} ./helm-charts
    echo '{"status":"ready"}'
  EOT
  ]
}

resource "helm_release" "aws_observability" {
  name      = "amazon-cloudwatch-observability"
  chart     = "./helm-charts/charts/amazon-cloudwatch-observability"
  namespace = kubernetes_namespace.cwagent.metadata[0].name

  set = [for name, value in local.helm_values : { name = name, value = value }]

  # Metric names are case-sensitive. The exclude drops DCGM_FI_DEV_SM_CLOCK, and the lowercase entry
  # must not drop DCGM_FI_DEV_GPU_TEMP.
  values = local.is_gpu_filters ? [yamlencode({
    otelFilters = {
      namespaces  = { exclude = ["gpu-drop"] }
      metricNames = { exclude = ["DCGM_FI_DEV_SM_CLOCK", "dcgm_fi_dev_gpu_temp"] }
    }
  })] : []

  depends_on = [
    data.external.clone_helm_chart,
    aws_iam_role_policy_attachment.cwagent_server_policy,
  ]
}

# dcgm-exporter's own pods have real, kubelet-level startup races independent of CloudWatch metrics
# propagation (confirmed: run 49574948935, 2026-12-15 -- FailedMount "ConfigMap ... not registered"
# and NetworkNotReady events, 2-5 pod restarts before stabilizing, all self-healed by kubelet's own
# retry logic, no action needed from us). Waiting here for the pods to actually report Ready, instead
# of folding that variable startup time into the *_workload_ready resources' fixed propagation-delay
# sleep, means that sleep only has to cover the one thing it was sized for.
#
# Uses `kubectl rollout status` on the DaemonSet, not `kubectl wait` on pods matched by a label --
# `kubectl wait` only operates on whichever pods already exist at the instant it runs, so on the gpu
# suite (two GPU node pools, two expected dcgm-exporter pods) it reported success after confirming
# only the one pod that happened to exist already, never noticing the second pod didn't even exist
# yet (confirmed: run 49595674519, 2026-12-15 -- "pod/dcgm-exporter-z6vkz condition met" after 27s,
# while the other pod took 7+ minutes to even get created). `rollout status` instead tracks the
# DaemonSet's own desiredNumberScheduled/numberReady fields, which stay accurate regardless of when
# each pod actually gets created.
resource "null_resource" "dcgm_exporter_ready" {
  count = local.gpu_suite ? 1 : 0
  # Must wait for both GPU node pools to exist, not just the chart install -- without this, the
  # DaemonSet's own desiredNumberScheduled can still be artificially low (counting only whichever
  # nodes already existed at the moment this ran), so rollout status reports "done" correctly for
  # that stale count and this resource finishes seconds after being created, long before the actual
  # GPU nodes are even registered. Confirmed: run 49614009312, 2026-12-15 -- this resource completed
  # in 4s, a full 5 minutes before null_resource.nvidia_driver_installer even started, and the idle
  # node's DCGM metrics never showed up at all for the rest of that run.
  depends_on = [
    helm_release.aws_observability,
    google_container_node_pool.gpu_multi,
    google_container_node_pool.gpu_single,
    null_resource.nvidia_driver_installer,
  ]
  provisioner "local-exec" {
    command = <<-EOT
      DS=""
      for i in $(seq 1 30); do
        DS=$(${local.kubectl} get daemonset -l k8s-app=dcgm-exporter -o name 2>/dev/null)
        [ -n "$DS" ] && break
        sleep 10
      done
      if [ -z "$DS" ]; then
        echo "--- dcgm-exporter DaemonSet never appeared ---"
        exit 0
      fi
      ${local.kubectl} rollout status "$DS" --timeout=10m || {
        echo "--- dcgm-exporter pods never reached Ready ---"
        ${local.kubectl} get pods -l k8s-app=dcgm-exporter -o wide || true
        for p in $(${local.kubectl} get pods -l k8s-app=dcgm-exporter -o name); do
          echo "-- describe $p --"
          ${local.kubectl} describe "$p" || true
          echo "-- logs $p --"
          ${local.kubectl} logs "$p" --all-containers --tail=200 || true
        done
      }
    EOT
  }
}

#####################################################################
# Point the chart's agent at the image under test
#####################################################################
resource "null_resource" "update_image" {
  depends_on = [helm_release.aws_observability, kubernetes_secret.ecr_pull]
  triggers   = { timestamp = timestamp() }
  provisioner "local-exec" {
    command = <<-EOT
      sleep 30
      ${local.kubectl} patch serviceaccount ${local.service_account_name} \
        -p '{"imagePullSecrets":[{"name":"${kubernetes_secret.ecr_pull.metadata[0].name}"}]}'
      ${local.kubectl} patch AmazonCloudWatchAgent cloudwatch-agent --type='json' \
        -p='[{"op": "replace", "path": "/spec/image", "value": "${local.cwagent_image_repo}:${var.cwagent_image_tag}"}]'
      sleep 10
    EOT
  }
}

resource "null_resource" "restart_pods" {
  depends_on = [null_resource.update_image]
  triggers   = { timestamp = timestamp() }
  provisioner "local-exec" {
    command = <<-EOT
      ${local.kubectl} rollout restart daemonset/cloudwatch-agent
      ${local.kubectl} rollout status daemonset/cloudwatch-agent --timeout=300s
    EOT
  }
}

#####################################################################
# Load generator: pushes OTLP to localhost:4318 for 3 min via hostNetwork
#####################################################################
# See otlp_load_generator.sh for what the payloads carry and why.
resource "kubernetes_job_v1" "otlp_load" {
  count = (local.is_standard || local.gpu_suite || local.is_gpu_managed) ? 0 : 1
  metadata {
    name      = "otlp-load-generator"
    namespace = kubernetes_namespace.cwagent.metadata[0].name
  }

  spec {
    backoff_limit = 0

    template {
      metadata {
        labels = { app = "otlp-load" }
      }

      spec {
        host_network   = true
        dns_policy     = "ClusterFirstWithHostNet"
        restart_policy = "Never"

        container {
          name    = "load-gen"
          image   = "curlimages/curl:8.8.0"
          command = ["/bin/sh", "-c"]
          args = [templatefile("${path.module}/../../otlp_load_generator.sh", {
            prefix           = "gke"
            service_name     = local.load_gen_service_name
            instance_id      = google_container_cluster.cwagent.name
            endpoint         = "http://127.0.0.1:4318"
            duration_seconds = local.load_gen_duration_seconds
          })]
        }
      }
    }
  }

  wait_for_completion = true
  timeouts {
    create = "10m"
  }

  depends_on = [null_resource.restart_pods]
}

#####################################################################
# Test workloads for the standard suite. They copy terraform/eks/daemon/otel (and the AKS standard
# suite), so the kube-state-metrics workload metrics (statefulset, job, cronjob, replicaset,
# deployment) have data and the tests have known workloads to compare against. They land on the
# default pool, which carries the node-color=blue label in this suite.
#####################################################################
resource "kubernetes_deployment_v1" "nginx_test" {
  count = local.is_standard ? 1 : 0
  metadata {
    name      = "nginx-test"
    namespace = "default"
  }
  spec {
    replicas = 1
    selector { match_labels = { app = "nginx-test" } }
    template {
      metadata { labels = { app = "nginx-test" } }
      spec {
        container {
          name  = "nginx"
          image = "public.ecr.aws/nginx/nginx:latest"
          port { container_port = 80 }
        }
      }
    }
  }
  depends_on = [google_container_cluster.cwagent]
}

resource "kubernetes_service_v1" "ksm_statefulset_headless" {
  count = local.is_standard ? 1 : 0
  metadata {
    name      = "ksm-test-statefulset"
    namespace = "default"
  }
  spec {
    cluster_ip = "None"
    selector   = { app = "ksm-test-statefulset" }
    port {
      port = 80
      name = "placeholder"
    }
  }
  depends_on = [google_container_cluster.cwagent]
}

resource "kubernetes_stateful_set_v1" "ksm_statefulset" {
  count = local.is_standard ? 1 : 0
  metadata {
    name      = "ksm-test-statefulset"
    namespace = "default"
  }
  spec {
    replicas     = 1
    service_name = kubernetes_service_v1.ksm_statefulset_headless[0].metadata[0].name
    selector { match_labels = { app = "ksm-test-statefulset" } }
    template {
      metadata { labels = { app = "ksm-test-statefulset" } }
      spec {
        node_selector = { "ci-test.example.com/node-color" = "blue" }
        container {
          name  = "pause"
          image = "registry.k8s.io/pause:3.9"
          resources { requests = { cpu = "10m", memory = "16Mi" } }
        }
      }
    }
  }
}

resource "kubernetes_cron_job_v1" "ksm_cronjob" {
  count = local.is_standard ? 1 : 0
  metadata {
    name      = "ksm-test-cronjob"
    namespace = "default"
  }
  spec {
    schedule                      = "*/5 * * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 1
    job_template {
      metadata {}
      spec {
        template {
          metadata { labels = { app = "ksm-test-cronjob" } }
          spec {
            node_selector  = { "ci-test.example.com/node-color" = "blue" }
            restart_policy = "Never"
            container {
              name    = "echo"
              image   = "busybox:1.36"
              command = ["echo", "ksm-test"]
              resources { requests = { cpu = "10m", memory = "16Mi" } }
            }
          }
        }
      }
    }
  }
  depends_on = [google_container_cluster.cwagent]
}

resource "kubernetes_job_v1" "ksm_job" {
  count = local.is_standard ? 1 : 0
  metadata {
    name      = "ksm-test-job"
    namespace = "default"
  }
  spec {
    ttl_seconds_after_finished = 86400
    template {
      metadata { labels = { app = "ksm-test-job" } }
      spec {
        node_selector  = { "ci-test.example.com/node-color" = "blue" }
        restart_policy = "Never"
        container {
          name    = "echo"
          image   = "busybox:1.36"
          command = ["echo", "ksm-test"]
          resources { requests = { cpu = "10m", memory = "16Mi" } }
        }
      }
    }
  }
  depends_on = [google_container_cluster.cwagent]
}

# The kubernetes provider has no ReplicaSet resource, so apply one with kubectl.
resource "null_resource" "ksm_replicaset" {
  count      = local.is_standard ? 1 : 0
  depends_on = [google_container_cluster.cwagent, local_sensitive_file.kubeconfig]
  provisioner "local-exec" {
    command = <<-EOT
      cat <<'EOF' | kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' apply -f -
      apiVersion: apps/v1
      kind: ReplicaSet
      metadata:
        name: ksm-test-replicaset
        namespace: default
      spec:
        replicas: 1
        selector:
          matchLabels:
            app: ksm-test-replicaset
        template:
          metadata:
            labels:
              app: ksm-test-replicaset
          spec:
            nodeSelector:
              ci-test.example.com/node-color: blue
            containers:
            - name: pause
              image: registry.k8s.io/pause:3.9
              resources:
                requests:
                  cpu: 10m
                  memory: 16Mi
      EOF
    EOT
  }
}

# Waits for the workloads, then 240 s for metrics to reach CloudWatch, as the EKS and AKS stacks do
# before go test. A workload that is not ready does not stop the apply, so diagnostics and test
# results still appear.
resource "null_resource" "standard_workload_ready" {
  count = local.is_standard ? 1 : 0
  provisioner "local-exec" {
    command = <<-EOT
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default rollout status deployment/nginx-test --timeout=300s \
        || echo "nginx-test not ready; continuing to diagnostics and tests"
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default rollout status statefulset/ksm-test-statefulset --timeout=300s \
        || echo "ksm-test-statefulset not ready; continuing to diagnostics and tests"
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default wait --for=condition=complete job/ksm-test-job --timeout=300s \
        || echo "ksm-test-job not complete; continuing to diagnostics and tests"
      sleep 240
    EOT
  }
  depends_on = [
    null_resource.restart_pods,
    kubernetes_deployment_v1.nginx_test,
    kubernetes_stateful_set_v1.ksm_statefulset,
    kubernetes_cron_job_v1.ksm_cronjob,
    kubernetes_job_v1.ksm_job,
    null_resource.ksm_replicaset,
  ]
}

#####################################################################
# gpu_filters and gpu: the shared multi-GPU node pool, manually-managed NVIDIA
# driver + device plugin, and (gpu only) the idle single-GPU node pool.
# Mirrors terraform/eks/daemon/otel-gpu-filters's and otel-gpu's gpu_multi /
# gpu_single node groups.
#####################################################################
resource "google_container_node_pool" "gpu_multi" {
  count      = local.gpu_suite ? 1 : 0
  name       = "gpu-multi"
  cluster    = google_container_cluster.cwagent.name
  location   = google_container_cluster.cwagent.location
  node_count = 1

  node_config {
    machine_type = var.gke_gpu_machine_type
    disk_size_gb = 100
    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]

    # local.gke_driver_version's own comment covers why this is uniform across suites: staying on
    # INSTALLATION_DISABLED keeps the chart's own device-plugin/dcgm-exporter in the test path for every
    # GPU suite instead of GKE's bundled equivalents.
    guest_accelerator {
      type  = var.gke_gpu_accelerator_type
      count = var.gke_gpu_accelerator_count
      gpu_driver_installation_config {
        gpu_driver_version = local.gke_driver_version
      }
    }

    labels = merge(
      {
        "ci-test.example.com/multi-gpu"           = "true"
        "gke-no-default-nvidia-gpu-device-plugin" = "true"
        # The community device-plugin chart's default affinity (and the DRA driver chart's
        # kubeletPlugin affinity) requires one of a few node labels before it schedules at all --
        # Node Feature Discovery labels we don't run, or this one. Confirmed the hard way: run
        # 49281168175 (2026-12-14) showed the device-plugin pod never scheduled at all without it
        # ("0/2 nodes are available: 1 Insufficient nvidia.com/gpu"). EKS's own node groups set this
        # unconditionally for the same reason.
        "nvidia.com/gpu.present" = "true"
      },
      (local.is_gpu || local.is_gpu_dra) ? { "ci-test.example.com/node-color" = "green" } : {},
    )
  }
}

# gpu only: the idle node that contrasts host.type against gpu_multi above.
resource "google_container_node_pool" "gpu_single" {
  count      = local.is_gpu ? 1 : 0
  name       = "gpu-single"
  cluster    = google_container_cluster.cwagent.name
  location   = google_container_cluster.cwagent.location
  node_count = 1

  node_config {
    machine_type = var.gke_gpu_single_machine_type
    disk_size_gb = 100
    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]

    guest_accelerator {
      type  = var.gke_gpu_accelerator_type
      count = 1
      gpu_driver_installation_config {
        # See local.gke_driver_version's own comment -- uniform across suites.
        gpu_driver_version = local.gke_driver_version
      }
    }

    labels = {
      "ci-test.example.com/node-color"          = "green"
      "gke-no-default-nvidia-gpu-device-plugin" = "true"
      "nvidia.com/gpu.present"                  = "true"
    }
  }
}

# Runs GKE's real driver-installation tool, cos-gpu-installer, directly ourselves, bypassing GKE's own
# bundled device-plugin pod that normally gates it on gke-no-default-nvidia-gpu-device-plugin being
# unset. Confirmed the hard way in a live debug cluster: that bundled pod skips the install entirely
# once the label is set (it suppresses driver-install and device-plugin together, not just the
# device-plugin), and the older GoogleCloudPlatform/container-engine-accelerators installer this
# replaced never reliably reached the host's real driver path. cos-gpu-installer, GKE's own tool
# (image cos-nvidia-installer:fixed, pre-cached on every COS node), installs correctly when invoked
# directly: confirmed real kernel modules loaded and libnvidia-ml.so landed at
# /home/kubernetes/bin/nvidia/lib64 via the same bind-mount convention GKE's own bundle uses
# (kubernetes-bin volume: host /home/kubernetes/bin at container path /usr/local).
resource "null_resource" "nvidia_driver_installer" {
  count      = local.gpu_suite ? 1 : 0
  depends_on = [google_container_node_pool.gpu_multi, google_container_node_pool.gpu_single, local_sensitive_file.kubeconfig]
  provisioner "local-exec" {
    command = <<-EOT
      cat <<'EOF' | kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' apply -f -
      apiVersion: apps/v1
      kind: DaemonSet
      metadata:
        name: nvidia-driver-installer
        namespace: kube-system
      spec:
        selector:
          matchLabels:
            app: nvidia-driver-installer
        template:
          metadata:
            labels:
              app: nvidia-driver-installer
          spec:
            nodeSelector:
              nvidia.com/gpu.present: "true"
            tolerations:
            - key: nvidia.com/gpu
              operator: Exists
              effect: NoSchedule
            hostPID: true
            containers:
            - name: nvidia-driver-installer
              image: cos-nvidia-installer:fixed
              # readinessProbe below is what actually gates rollout status below on install completion
              # (success or failure) -- without it, Kubernetes marks the container Ready as soon as the
              # shell starts, not once /cos-gpu-installer finishes.
              command: ["sh", "-c", "/cos-gpu-installer install; touch /tmp/install-done; sleep infinity"]
              securityContext:
                privileged: true
              readinessProbe:
                exec:
                  command: ["test", "-f", "/tmp/install-done"]
                periodSeconds: 5
                failureThreshold: 120
              env:
              - name: NVIDIA_INSTALL_DIR_HOST
                value: /home/kubernetes/bin/nvidia
              - name: NVIDIA_INSTALL_DIR_CONTAINER
                value: /usr/local/nvidia
              - name: VULKAN_ICD_DIR_HOST
                value: /home/kubernetes/bin/nvidia/vulkan/icd.d
              - name: VULKAN_ICD_DIR_CONTAINER
                value: /etc/vulkan/icd.d
              - name: ROOT_MOUNT_DIR
                value: /root
              - name: COS_TOOLS_DIR_HOST
                value: /var/lib/cos-tools
              - name: COS_TOOLS_DIR_CONTAINER
                value: /build/cos-tools
              volumeMounts:
              - name: dev
                mountPath: /dev
              - name: nvidia-config
                mountPath: /etc/nvidia
              - name: vulkan-icd-mount
                mountPath: /etc/vulkan/icd.d
              - name: root-mount
                mountPath: /root
              - name: kubernetes-bin
                mountPath: /usr/local
              - name: cos-tools
                mountPath: /build/cos-tools
            volumes:
            - name: dev
              hostPath:
                path: /dev
            - name: nvidia-config
              hostPath:
                path: /etc/nvidia
                type: DirectoryOrCreate
            - name: vulkan-icd-mount
              hostPath:
                path: /home/kubernetes/bin/nvidia/vulkan/icd.d
                type: DirectoryOrCreate
            - name: root-mount
              hostPath:
                path: /
                type: Directory
            - name: kubernetes-bin
              hostPath:
                path: /home/kubernetes/bin
                type: Directory
            - name: cos-tools
              hostPath:
                path: /var/lib/cos-tools
                type: DirectoryOrCreate
      EOF
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system rollout status daemonset/nvidia-driver-installer --timeout=10m
    EOT
  }
}

resource "helm_release" "nvidia_device_plugin" {
  count      = local.needs_device_plugin ? 1 : 0
  name       = "nvidia-device-plugin"
  repository = "https://nvidia.github.io/k8s-device-plugin"
  chart      = "nvidia-device-plugin"
  namespace  = "kube-system"
  # Same reason as helm_release.nvidia_dra_driver's own wait=false: a stuck pod (ContainerCreating,
  # ERROR_LIBRARY_NOT_FOUND, etc.) fails the whole apply here with a generic "context deadline exceeded"
  # at Helm's 5-minute default, before any gpu-burn pod gets created at all -- confirmed: run
  # 49364779669 (2026-12-14), gpu suite, 2 nodes to match. wait=false lets apply continue to the
  # gpu-burn/multi-gpu-burn resources' own 10-minute diagnostics instead.
  wait = false

  set = [
    { name = "tolerations[0].key", value = "nvidia.com/gpu" },
    { name = "tolerations[0].operator", value = "Exists" },
    { name = "tolerations[0].effect", value = "NoSchedule" },
    # Points the chart at the real path null_resource.nvidia_driver_installer's cos-gpu-installer
    # writes to (confirmed in a live debug cluster -- see that resource's own comment).
    { name = "nvidiaDriverRoot", value = "/home/kubernetes/bin/nvidia" },
    # The chart's default container security context drops all capabilities and relies on the NVIDIA
    # Container Toolkit + CDI to grant device access declaratively -- but cos-gpu-installer only
    # installs the kernel driver and bare NVML userspace libs, not the full container toolkit, so CDI is
    # unconfigured here. Without this, NVML fails with a generic "Unknown Error" even with the driver
    # genuinely installed and /dev/nvidia* genuinely present (confirmed in the live debug cluster).
    { name = "securityContext.privileged", value = "true" },
  ]

  depends_on = [google_container_node_pool.gpu_multi, google_container_node_pool.gpu_single, null_resource.nvidia_driver_installer]
}

# The chart's device-plugin container has no values-based hook to add a custom volume (confirmed by
# reading its DaemonSet template source directly: templates/daemonset-device-plugin.yml hardcodes its
# volumes/volumeMounts lists with no extraVolumes equivalent), so the one remaining gap --
# a raw /dev hostPath mount, needed for NVML to reach the newly-loaded kernel module's device nodes
# (confirmed in the live debug cluster: without it, NVML fails with "Driver Not Loaded" even with the
# driver genuinely installed) -- is patched onto the rendered DaemonSet directly instead of forking the
# chart. Patching the running DaemonSet's pod template alone doesn't restart the already-running pod,
# so the existing pod is deleted afterward to pick up the patched spec.
resource "null_resource" "nvidia_device_plugin_dev_mount" {
  count      = local.needs_device_plugin ? 1 : 0
  depends_on = [helm_release.nvidia_device_plugin]
  provisioner "local-exec" {
    command = <<-EOT
      # Not a label selector: the chart also creates a separate mps-control-daemon DaemonSet sharing
      # app.kubernetes.io/instance/name with this one, so a selector-based lookup here returned two
      # objects on one newline-joined line and broke kubectl's resource/name parsing (confirmed: run
      # 49518974706/49519126547, 2026-12-15, "arguments in resource/name form may not have more than
      # one slash"). The release name matches the chart name, so its DaemonSet's real name is exactly
      # the release name below -- no ambiguity.
      DS=daemonset/nvidia-device-plugin
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system patch "$DS" --type=json -p='[
        {"op": "add", "path": "/spec/template/spec/volumes/-", "value": {"name": "dev", "hostPath": {"path": "/dev"}}},
        {"op": "add", "path": "/spec/template/spec/containers/0/volumeMounts/-", "value": {"name": "dev", "mountPath": "/dev"}}
      ]'
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system get pods -o name | grep '^pod/nvidia-device-plugin-' | grep -v mps-control-daemon | xargs -r -n1 kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system delete --wait=false
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system rollout status "$DS" --timeout=5m
    EOT
  }
}

# gpu only: one Deployment on the multi-GPU node, holding 1 of its 2 GPUs. The other 1 stays unused,
# and the idle single-GPU node never gets a workload -- see dcgm_test.go/multi_gpu_test.go's
# idle-vs-active and host.type checks.
#
# The container needs the same driver-root visibility fix as helm_release.nvidia_device_plugin's own
# nvidiaDriverRoot -- without it, the container's own dynamic linker can't find libcuda.so.1 at all
# (confirmed the hard way on a hand-rolled debug cluster, 2026-12-16: deployment rolled out and stayed
# Running, process attached to the GPU per nvidia-smi, DCGM even reports correlated series for it, but
# the actual gpu_burn binary crashed at exec time on the missing library -- genuinely zero utilization
# forever, not a timing issue). DCGM's own pod/container correlation only reflects which cgroup a GPU
# device node is assigned to, not whether the process using it ever successfully initializes CUDA, so
# every *correlation*-style check (TestMultiGPUCorrelatedCount, TestDCGMGpuburnContainerName, etc.)
# passes regardless -- only a genuine utilization check like TestDCGMActiveNodeNonzero catches this.
resource "null_resource" "multi_gpu_burn" {
  count      = local.is_gpu ? 1 : 0
  depends_on = [null_resource.nvidia_device_plugin_dev_mount]
  provisioner "local-exec" {
    command = <<-EOT
      cat <<'EOF' | kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' apply -f -
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: multi-gpu-burn
        namespace: default
      spec:
        replicas: 1
        selector:
          matchLabels:
            app: multi-gpu-burn
        template:
          metadata:
            labels:
              app: multi-gpu-burn
              ci-test.example.com/pod-color: magenta
          spec:
            tolerations:
            - key: nvidia.com/gpu
              operator: Exists
              effect: NoSchedule
            nodeSelector:
              ci-test.example.com/multi-gpu: "true"
            containers:
            - name: gpu-burn
              image: chrstnhntschl/gpu_burn:latest
              args: ["3600"]
              env:
              - name: LD_LIBRARY_PATH
                value: /usr/local/nvidia/lib64:/lib/x86_64-linux-gnu
              securityContext:
                privileged: true
              resources:
                limits:
                  nvidia.com/gpu: "1"
              volumeMounts:
              - name: nvidia-driver-root
                mountPath: /usr/local/nvidia
                readOnly: true
            volumes:
            - name: nvidia-driver-root
              hostPath:
                path: /home/kubernetes/bin/nvidia
      EOF
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default rollout status deployment/multi-gpu-burn --timeout=10m || {
        echo "--- node allocatable ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}'
        echo "--- multi-gpu-burn pod events ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default describe pods -l app=multi-gpu-burn
        echo "--- multi-gpu-burn container logs ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default logs -l app=multi-gpu-burn --all-containers --tail=200 || true
        echo "--- kube-system nvidia-related pods ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system get pods -o wide | grep -i nvidia || true
        echo "--- kube-system nvidia-related pod events ---"
        for p in $(kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system get pods -o name | grep -i nvidia); do
          echo "-- $p --"
          kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system describe "$p" || true
        done
        echo "--- kube-system nvidia-related pod logs ---"
        for p in $(kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system get pods -o name | grep -i nvidia); do
          echo "-- $p --"
          kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system logs "$p" --all-containers --tail=200 || true
        done
        exit 1
      }
      # Rollout success only means the pod reached Ready -- it says nothing about whether the
      # gpu-burn process inside is actually driving GPU load (confirmed the hard way: run
      # 49647248769, 2026-12-15 -- rollout succeeded, pod stayed Running, but DCGM_FI_DEV_GPU_UTIL
      # read a genuine 0 for the pod's whole lifetime per CloudWatch). Capture its own stdout and an
      # independent nvidia-smi reading unconditionally, not just on rollout failure, so the next
      # occurrence has direct evidence instead of requiring a CloudWatch lookup after the fact.
      echo "--- multi-gpu-burn container logs (unconditional) ---"
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default logs -l app=multi-gpu-burn --tail=50 || true
      echo "--- multi-gpu-burn nvidia-smi (unconditional) ---"
      POD=$(kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default get pods -l app=multi-gpu-burn -o jsonpath='{.items[0].metadata.name}')
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default exec "$POD" -- nvidia-smi || true
    EOT
  }
}

# gpu only: no agent runs, and no test queries, before DCGM has had time to report the single-GPU
# node's idle series alongside the multi-GPU node's, and metrics have propagated to CloudWatch (same
# 6-minute wait as terraform/eks/daemon/otel-gpu's validator).
resource "null_resource" "gpu_workload_ready" {
  count      = local.is_gpu ? 1 : 0
  depends_on = [null_resource.restart_pods, null_resource.multi_gpu_burn, null_resource.dcgm_exporter_ready]
  provisioner "local-exec" {
    command = "sleep 360"
  }
}

# Same driver-root visibility fix as null_resource.multi_gpu_burn's own container -- see that
# resource's comment.
resource "null_resource" "gpu_burn" {
  for_each   = toset(local.gpu_burn_namespaces)
  depends_on = [null_resource.nvidia_device_plugin_dev_mount]
  provisioner "local-exec" {
    command = <<-EOT
      cat <<'EOF' | kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' apply -f -
      apiVersion: v1
      kind: Namespace
      metadata:
        name: ${each.key}
      ---
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: gpu-burn
        namespace: ${each.key}
      spec:
        replicas: 1
        selector:
          matchLabels:
            app: gpu-burn
        template:
          metadata:
            labels:
              app: gpu-burn
          spec:
            tolerations:
            - key: nvidia.com/gpu
              operator: Exists
              effect: NoSchedule
            nodeSelector:
              ci-test.example.com/multi-gpu: "true"
            containers:
            - name: gpu-burn
              image: chrstnhntschl/gpu_burn:latest
              args: ["3600"]
              env:
              - name: LD_LIBRARY_PATH
                value: /usr/local/nvidia/lib64:/lib/x86_64-linux-gnu
              securityContext:
                privileged: true
              resources:
                limits:
                  nvidia.com/gpu: "1"
              volumeMounts:
              - name: nvidia-driver-root
                mountPath: /usr/local/nvidia
                readOnly: true
            volumes:
            - name: nvidia-driver-root
              hostPath:
                path: /home/kubernetes/bin/nvidia
      EOF
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n ${each.key} rollout status deployment/gpu-burn --timeout=10m || {
        echo "--- node allocatable ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}'
        echo "--- gpu-burn pod events (${each.key}) ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n ${each.key} describe pods -l app=gpu-burn
        echo "--- gpu-burn container logs (${each.key}) ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n ${each.key} logs -l app=gpu-burn --all-containers --tail=200 || true
        echo "--- kube-system nvidia-related pods ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system get pods -o wide | grep -i nvidia || true
        echo "--- kube-system nvidia-related pod events ---"
        for p in $(kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system get pods -o name | grep -i nvidia); do
          echo "-- $p --"
          kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system describe "$p" || true
        done
        echo "--- kube-system nvidia-related pod logs ---"
        for p in $(kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system get pods -o name | grep -i nvidia); do
          echo "-- $p --"
          kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system logs "$p" --all-containers --tail=200 || true
        done
        exit 1
      }
    EOT
  }
}

# No agent runs before both gpu-burn pods hold their GPUs. Otherwise a GPU exports series without a pod
# before its pod starts, and they look the same as the stripped gpu-drop GPU (see gpu_filters_test.go).
resource "null_resource" "gpu_filters_workload_ready" {
  count      = local.is_gpu_filters ? 1 : 0
  depends_on = [null_resource.restart_pods, null_resource.gpu_burn, null_resource.dcgm_exporter_ready]
  provisioner "local-exec" {
    command = "sleep 240"
  }
}

#####################################################################
# gpu_dra: the NVIDIA DRA driver chart, replacing the device plugin, and a burn workload that claims 1
# of the multi-GPU node's 2 GPUs via a ResourceClaimTemplate instead of the nvidia.com/gpu device-plugin
# resource. Mirrors terraform/eks/daemon/otel-gpu-dra, with the same chart flags.
#####################################################################
resource "helm_release" "nvidia_dra_driver" {
  count            = local.is_gpu_dra ? 1 : 0
  depends_on       = [google_container_node_pool.gpu_multi, null_resource.nvidia_driver_installer]
  name             = "nvidia-dra-driver-gpu"
  repository       = var.nvidia_dra_repo
  chart            = "nvidia-dra-driver-gpu"
  namespace        = "nvidia-dra-driver-gpu"
  create_namespace = true
  version          = var.nvidia_dra_chart_version != "" ? var.nvidia_dra_chart_version : null
  # Same reason as helm_release.aws_observability: if the kubeletPlugin DaemonSet doesn't reach Ready in
  # time, wait=true (Helm's default) fails the whole apply with a generic "context deadline exceeded"
  # and no pod-level detail (confirmed: run 49354033653, 2026-12-14). wait=false lets apply continue to
  # null_resource.gpu_burn_dra's own diagnostics, which dump the actual pod logs on failure.
  wait = false

  set = [
    { name = "gpuResourcesEnabledOverride", value = "true" },
    { name = "resources.gpus.enabled", value = "true" },
    { name = "resources.computeDomains.enabled", value = "false" },
    # nodeSelector map values must be strings; type=string stops the provider coercing "true" to a bool
    # (which fails DaemonSet unmarshalling).
    { name = "kubeletPlugin.nodeSelector.ci-test\\.example\\.com/multi-gpu", value = "true", type = "string" },
    # EKS's gpu_dra node group runs untainted (no other workload needs protecting from it, so EKS adds
    # no taint at all) -- the chart's kubeletPlugin has no default toleration because of that. GKE
    # auto-taints every GPU node (nvidia.com/gpu=present:NoSchedule) regardless of what we declare, so
    # without this the kubeletPlugin DaemonSet matches zero nodes and deploys no pods at all. Confirmed
    # the hard way: run 49346476559 (2026-12-14) showed "No resources found in nvidia-dra-driver-gpu
    # namespace" after a suspiciously fast 5s helm install -- Helm's --wait considered a 0-desired
    # DaemonSet already satisfied.
    { name = "kubeletPlugin.tolerations[0].key", value = "nvidia.com/gpu" },
    { name = "kubeletPlugin.tolerations[0].operator", value = "Exists" },
    { name = "kubeletPlugin.tolerations[0].effect", value = "NoSchedule" },
    # The chart's default kubeletPlugin pod template requests a system-critical PriorityClass
    # (system-node-critical/system-cluster-critical). GKE restricts those to kube-system via a resource
    # quota scope; this chart installs into its own namespace (nvidia-dra-driver-gpu), same as EKS's own
    # terraform does, so this is a GKE-side quota restriction, not something wrong in the port. Without
    # this override: "Error creating: insufficient quota to match these scopes" from the
    # daemonset-controller itself, 0 pods ever created (run 49371391594, 2026-12-14).
    { name = "kubeletPlugin.priorityClassName", value = "" },
    # Same fix, same reason as helm_release.nvidia_device_plugin's own nvidiaDriverRoot -- see that
    # one's comment. /usr/local/nvidia is only the container-side bind-mount path cos-gpu-installer
    # itself sees; the real host path every consumer (device-plugin and this chart alike) needs to
    # point at is /home/kubernetes/bin/nvidia.
    { name = "nvidiaDriverRoot", value = "/home/kubernetes/bin/nvidia" },
  ]
}

# kubeletPlugin has the same underlying NVML dependency as helm_release.nvidia_device_plugin's
# container, so it likely needs the same /dev mount + privileged securityContext fix -- not yet
# confirmed against this chart's own DaemonSet template, which may expose these differently (or not at
# all) from the community device-plugin chart. Re-check before relying on gpu_dra passing.

resource "null_resource" "gpu_burn_dra" {
  count      = local.is_gpu_dra ? 1 : 0
  depends_on = [helm_release.nvidia_dra_driver]
  provisioner "local-exec" {
    command = <<-EOT
      cat <<'EOF' | kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' apply -f -
      apiVersion: resource.k8s.io/v1
      kind: ResourceClaimTemplate
      metadata:
        name: gpu-1
        namespace: default
      spec:
        spec:
          devices:
            requests:
            - name: gpu
              exactly:
                deviceClassName: gpu.nvidia.com
                count: 1
      ---
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: gpu-burn-dra
        namespace: default
      spec:
        replicas: 1
        revisionHistoryLimit: 2
        progressDeadlineSeconds: 300
        selector:
          matchLabels:
            app: gpu-burn-dra
        template:
          metadata:
            labels:
              app: gpu-burn-dra
              ci-test.example.com/pod-color: magenta
          spec:
            tolerations:
            - key: nvidia.com/gpu
              operator: Exists
              effect: NoSchedule
            nodeSelector:
              ci-test.example.com/multi-gpu: "true"
            resourceClaims:
            - name: gpu
              resourceClaimTemplateName: gpu-1
            containers:
            - name: gpu-burn
              image: chrstnhntschl/gpu_burn:latest
              args: ["3600"]
              resources:
                claims:
                - name: gpu
      EOF
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default rollout status deployment/gpu-burn-dra --timeout=10m || {
        echo "--- DeviceClass / ResourceSlice ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' get deviceclass,resourceslice -o wide
        echo "--- gpu-burn-dra pod events ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default describe pods -l app=gpu-burn-dra
        echo "--- gpu-burn-dra container logs ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default logs -l app=gpu-burn-dra --all-containers --tail=200 || true
        echo "--- DRA driver daemonsets (desired/current/ready reveal affinity/toleration mismatches even with 0 pods) ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n nvidia-dra-driver-gpu get daemonsets -o wide
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n nvidia-dra-driver-gpu describe daemonsets || true
        echo "--- DRA driver pods ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n nvidia-dra-driver-gpu get pods -o wide
        echo "--- DRA driver pod events ---"
        for p in $(kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n nvidia-dra-driver-gpu get pods -o name); do
          echo "-- $p --"
          kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n nvidia-dra-driver-gpu describe "$p" || true
        done
        echo "--- DRA driver pod logs ---"
        for p in $(kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n nvidia-dra-driver-gpu get pods -o name); do
          echo "-- $p --"
          kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n nvidia-dra-driver-gpu logs "$p" --all-containers --tail=200 || true
        done
        exit 1
      }
    EOT
  }
}

# No agent runs, and no test queries, before DCGM has correlated the claimed GPU to gpu-burn-dra and
# metrics have propagated to CloudWatch (same 6-minute wait as terraform/eks/daemon/otel-gpu-dra's
# validator).
resource "null_resource" "gpu_dra_workload_ready" {
  count      = local.is_gpu_dra ? 1 : 0
  depends_on = [null_resource.restart_pods, null_resource.gpu_burn_dra, null_resource.dcgm_exporter_ready]
  provisioner "local-exec" {
    command = "sleep 360"
  }
}

#####################################################################
# gpu_managed: GKE's own auto-managed driver path (gpu-driver-version=default), as opposed to the
# three suites above, which all self-install the driver via cos-gpu-installer and run our own
# chart's device-plugin/dcgm-exporter. This suite deliberately uses none of that -- GKE's own
# bundled device plugin and managed dcgm-exporter (namespace gke-managed-system) do the whole job,
# and the chart's existing prometheus/cw_k8s_ci_v0_dcgm_gke_managed scrape receiver (gated only on
# k8sMode: GKE, not suite-specific) already knows how to reach it.
#####################################################################
resource "google_container_node_pool" "gpu_managed" {
  count      = local.is_gpu_managed ? 1 : 0
  name       = "gpu-managed"
  cluster    = google_container_cluster.cwagent.name
  location   = google_container_cluster.cwagent.location
  node_count = 1

  node_config {
    machine_type = var.gke_gpu_single_machine_type
    disk_size_gb = 100
    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]

    guest_accelerator {
      type  = var.gke_gpu_accelerator_type
      count = 1
      gpu_driver_installation_config {
        gpu_driver_version = "DEFAULT"
      }
    }

    # No gke-no-default-nvidia-gpu-device-plugin / nvidia.com/gpu.present labels here -- those exist
    # only to opt into our own chart's device-plugin/dcgm-exporter instead of GKE's bundled ones,
    # which is the opposite of what this suite wants.
    labels = {
      "ci-test.example.com/node-color" = "green"
    }
  }
}

resource "null_resource" "gpu_burn_managed" {
  count      = local.is_gpu_managed ? 1 : 0
  depends_on = [google_container_node_pool.gpu_managed, null_resource.restart_pods]
  provisioner "local-exec" {
    command = <<-EOT
      cat <<'EOF' | kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' apply -f -
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: gpu-burn-managed
        namespace: default
      spec:
        replicas: 1
        selector:
          matchLabels:
            app: gpu-burn-managed
        template:
          metadata:
            labels:
              app: gpu-burn-managed
              ci-test.example.com/pod-color: magenta
          spec:
            tolerations:
            - key: nvidia.com/gpu
              operator: Exists
              effect: NoSchedule
            nodeSelector:
              cloud.google.com/gke-nodepool: gpu-managed
            containers:
            - name: gpu-burn
              image: chrstnhntschl/gpu_burn:latest
              args: ["3600"]
              resources:
                limits:
                  nvidia.com/gpu: "1"
      EOF
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default rollout status deployment/gpu-burn-managed --timeout=10m || {
        echo "--- node allocatable ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}'
        echo "--- gpu-burn-managed pod events ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default describe pods -l app=gpu-burn-managed
        echo "--- gpu-burn-managed container logs ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n default logs -l app=gpu-burn-managed --all-containers --tail=200 || true
        echo "--- kube-system nvidia-related pods ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n kube-system get pods -o wide | grep -i nvidia || true
        echo "--- gke-managed-system pods ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system get pods -o wide || true
        exit 1
      }
    EOT
  }
}

resource "null_resource" "dcgm_exporter_gke_managed_ready" {
  count      = local.is_gpu_managed ? 1 : 0
  depends_on = [google_container_node_pool.gpu_managed]
  provisioner "local-exec" {
    command = <<-EOT
      DS=""
      for i in $(seq 1 60); do
        DS=$(kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system get daemonset -l app.kubernetes.io/name=gke-managed-dcgm-exporter -o name 2>/dev/null)
        [ -n "$DS" ] && break
        sleep 10
      done
      if [ -z "$DS" ]; then
        echo "--- GKE managed dcgm-exporter DaemonSet never appeared ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system get pods -o wide || true
        exit 0
      fi
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system rollout status "$DS" --timeout=15m || {
        echo "--- GKE managed dcgm-exporter pods never reached Ready ---"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system get pods -o wide || true
        for p in $(kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system get pods -l app.kubernetes.io/name=gke-managed-dcgm-exporter -o name); do
          echo "-- describe $p --"
          kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system describe "$p" || true
          echo "-- logs $p --"
          kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system logs "$p" --all-containers --tail=200 || true
        done
      }
    EOT
  }
}

resource "null_resource" "gpu_managed_workload_ready" {
  count      = local.is_gpu_managed ? 1 : 0
  depends_on = [null_resource.restart_pods, null_resource.gpu_burn_managed, null_resource.dcgm_exporter_gke_managed_ready]
  provisioner "local-exec" {
    command = "sleep 360"
  }
}

#####################################################################
# Diagnostics: surface agent pod state and logs in the job output so
# delivery failures are debuggable after the cluster is destroyed.
#####################################################################
resource "null_resource" "agent_diagnostics" {
  provisioner "local-exec" {
    command = <<-EOT
      ${local.kubectl} get pods -o wide || true
      ${local.kubectl} logs daemonset/cloudwatch-agent --tail=200 --prefix || true
      %{if local.gpu_suite~}
      echo "--- dcgm-exporter pods ---"
      ${local.kubectl} get pods -l k8s-app=dcgm-exporter -o wide || true
      for p in $(${local.kubectl} get pods -l k8s-app=dcgm-exporter -o name); do
        echo "-- describe $p --"
        ${local.kubectl} describe "$p" || true
        echo "-- logs $p --"
        ${local.kubectl} logs "$p" --all-containers --tail=200 --previous || true
        ${local.kubectl} logs "$p" --all-containers --tail=200 || true
      done
      %{endif~}
      %{if local.is_gpu_managed~}
      echo "--- GKE managed dcgm-exporter pods ---"
      kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system get pods -o wide || true
      for p in $(kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system get pods -l app.kubernetes.io/name=gke-managed-dcgm-exporter -o name); do
        echo "-- describe $p --"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system describe "$p" || true
        echo "-- logs $p --"
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system logs "$p" --all-containers --tail=200 --previous || true
        kubectl --kubeconfig='${local_sensitive_file.kubeconfig.filename}' -n gke-managed-system logs "$p" --all-containers --tail=200 || true
      done
      %{endif~}
    EOT
  }

  depends_on = [
    kubernetes_job_v1.otlp_load,
    null_resource.standard_workload_ready,
    null_resource.gpu_filters_workload_ready,
    null_resource.gpu_workload_ready,
    null_resource.gpu_dra_workload_ready,
    null_resource.gpu_managed_workload_ready,
  ]
}

#####################################################################
# Run Go integration test from the runner (validates CloudWatch)
#####################################################################
resource "null_resource" "integration_test" {
  provisioner "local-exec" {
    working_dir = "${path.module}/../../../"
    command     = <<-EOT
      go test -tags integration ${var.test_dir} -p 1 -timeout 30m \
        -computeType=GKE \
        -region=${var.region} \
        -cwaCommitSha=${var.cwa_github_sha} \
        -gkeClusterName=${google_container_cluster.cwagent.name} \
        -gcpProject=${var.gcp_project} \
        -gcpZone=${var.gcp_zone} \
        -v
    EOT

    environment = {
      AWS_REGION = var.region
      # The standard suite's ground-truth tests (k8s_helpers_test.go's getGroundTruth) need a
      # kubeconfig. Without this, it falls back to ~/.kube/config, which does not exist on a CI
      # runner (confirmed: run 45377121910, 2026-11-24, "no such file or directory"). The path must
      # be absolute: local_sensitive_file.kubeconfig.filename is relative to path.module, but this
      # local-exec's working_dir is the repo root, so the raw relative string doesn't resolve there
      # (confirmed: run 45587877438, 2026-11-25, "stat ./kubeconfig: no such file or directory").
      KUBECONFIG = abspath(local_sensitive_file.kubeconfig.filename)
    }
  }

  depends_on = [
    kubernetes_job_v1.otlp_load,
    null_resource.standard_workload_ready,
    null_resource.gpu_filters_workload_ready,
    null_resource.gpu_workload_ready,
    null_resource.gpu_dra_workload_ready,
    null_resource.gpu_managed_workload_ready,
    null_resource.agent_diagnostics,
  ]
}
