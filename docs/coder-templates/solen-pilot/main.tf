terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.0"
    }
    kubernetes = {
      source = "hashicorp/kubernetes"
    }
  }
}

provider "coder" {}
provider "kubernetes" {
  # false (default) = in-cluster auth via the Coder pod ServiceAccount
  # (RoleBinding coder -> coder-workspace-perms in ns coder: pods/pvc/deployments).
  config_path = var.use_kubeconfig == true ? "~/.kube/config" : null
}

data "coder_provisioner" "me" {}
data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

variable "use_kubeconfig" {
  type        = bool
  description = "Use host kubeconfig instead of in-cluster auth."
  default     = false
}

variable "namespace" {
  type        = string
  default     = "coder"
  description = "Kubernetes namespace for workspace pods/PVCs (RBAC-scoped; must exist)."
}

data "coder_parameter" "cpu" {
  type         = "number"
  name         = "cpu"
  display_name = "CPU"
  description  = "CPU limit (cores)."
  default      = "2"
  icon         = "/emojis/1f5a5.png"
  mutable      = true
  validation {
    min = 1
    max = 64
  }
  order = 1
}

data "coder_parameter" "memory" {
  type         = "number"
  name         = "memory"
  display_name = "Memory"
  description  = "Memory limit (GiB)."
  default      = "4"
  icon         = "/icon/memory.svg"
  mutable      = true
  validation {
    min = 1
    max = 256
  }
  order = 2
}

data "coder_parameter" "workspaces_volume_size" {
  name         = "workspaces_volume_size"
  display_name = "Workspaces volume size"
  description  = "Size of the /workspaces volume (GiB). local-path PVC, bound to the node."
  default      = "10"
  type         = "number"
  icon         = "/emojis/1f4be.png"
  mutable      = false
  validation {
    min = 1
    max = 256
  }
  order = 3
}

data "coder_parameter" "repo" {
  description  = "Git repository cloned into /workspaces; must contain devcontainer.json at the root."
  display_name = "Repository"
  mutable      = true
  name         = "repo"
  order        = 4
  type         = "string"
  default      = "https://github.com/ebpro/coder-pilot"
}

data "coder_parameter" "workspace_node" {
  name         = "workspace_node"
  display_name = "Workspace node"
  description  = "Node the workspace pod is scheduled on. compute-lsis-2 = amd64 (default, untainted); lima-arm64 = arm64 node (tainted kubernetes.io/arch=arm64:NoSchedule)."
  type         = "string"
  default      = "compute-lsis-2"
  icon         = "/emojis/1f5a5.png"
  mutable      = true
  option {
    name        = "compute-lsis-2 (amd64)"
    value       = "compute-lsis-2"
    description = "amd64 control-plane node (default)."
  }
  option {
    name        = "lima-arm64 (arm64)"
    value       = "lima-arm64"
    description = "arm64 worker node (lima-k3s-agent, tainted)."
  }
  order = 5
}

data "coder_parameter" "fallback_image" {
  default      = "codercom/enterprise-base:ubuntu"
  description  = "This image runs if the devcontainer fails to build."
  display_name = "Fallback Image"
  mutable      = true
  name         = "fallback_image"
  order        = 6
}

data "coder_parameter" "devcontainer_builder" {
  description  = "Envbuilder image that builds the devcontainer. Pinned (do not use :latest)."
  display_name = "Devcontainer Builder"
  mutable      = true
  name         = "devcontainer_builder"
  default      = "ghcr.io/coder/envbuilder:1.3.0"
  order        = 7
}

locals {
  deployment_name            = "coder-${lower(data.coder_workspace.me.id)}"
  devcontainer_builder_image = data.coder_parameter.devcontainer_builder.value
  git_author_name            = coalesce(data.coder_workspace_owner.me.full_name, data.coder_workspace_owner.me.name)
  git_author_email           = data.coder_workspace_owner.me.email
  repo_url                   = data.coder_parameter.repo.value
  # Node selection: lima-arm64 schedules the workspace pod on the arm64 node
  # (tainted kubernetes.io/arch=arm64:NoSchedule) and switches the agent/IDE arch.
  is_arm64   = data.coder_parameter.workspace_node.value == "lima-arm64"
  agent_arch = local.is_arm64 ? "arm64" : data.coder_provisioner.me.arch
  envbuilder_env = {
    "CODER_AGENT_TOKEN" : coder_agent.main.token,
    # Use the docker gateway if the access URL is 127.0.0.1
    "CODER_AGENT_URL" : replace(data.coder_workspace.me.access_url, "/localhost|127\\.0\\.0\\.1/", "host.docker.internal"),
    "ENVBUILDER_GIT_URL" : local.repo_url,
    # Use the docker gateway if the access URL is 127.0.0.1
    "ENVBUILDER_INIT_SCRIPT" : replace(coder_agent.main.init_script, "/localhost|127\\.0\\.0\\.1/", "host.docker.internal"),
    "ENVBUILDER_FALLBACK_IMAGE" : data.coder_parameter.fallback_image.value,
  }
}

resource "kubernetes_persistent_volume_claim_v1" "workspaces" {
  metadata {
    name      = "coder-${lower(data.coder_workspace.me.id)}-workspaces"
    namespace = var.namespace
    labels = {
      "app.kubernetes.io/name"     = "coder-${lower(data.coder_workspace.me.id)}-workspaces"
      "app.kubernetes.io/instance" = "coder-${lower(data.coder_workspace.me.id)}-workspaces"
      "app.kubernetes.io/part-of"  = "coder"
      "com.coder.resource"         = "true"
      "com.coder.workspace.id"     = data.coder_workspace.me.id
      "com.coder.workspace.name"   = data.coder_workspace.me.name
      "com.coder.user.id"          = data.coder_workspace_owner.me.id
      "com.coder.user.username"    = data.coder_workspace_owner.me.name
    }
    annotations = {
      "com.coder.user.email" = data.coder_workspace_owner.me.email
    }
  }
  wait_until_bound = false
  spec {
    access_modes = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "${data.coder_parameter.workspaces_volume_size.value}Gi"
      }
    }
    # Default StorageClass (local-path, WaitForFirstConsumer) — no explicit class.
  }
}

resource "kubernetes_deployment_v1" "main" {
  count = data.coder_workspace.me.start_count
  depends_on = [
    kubernetes_persistent_volume_claim_v1.workspaces
  ]
  wait_for_rollout = false
  metadata {
    name      = local.deployment_name
    namespace = var.namespace
    labels = {
      "app.kubernetes.io/name"     = "coder-workspace"
      "app.kubernetes.io/instance" = local.deployment_name
      "app.kubernetes.io/part-of"  = "coder"
      "com.coder.resource"         = "true"
      "com.coder.workspace.id"     = data.coder_workspace.me.id
      "com.coder.workspace.name"   = data.coder_workspace.me.name
      "com.coder.user.id"          = data.coder_workspace_owner.me.id
      "com.coder.user.username"    = data.coder_workspace_owner.me.name
    }
    annotations = {
      "com.coder.user.email" = data.coder_workspace_owner.me.email
    }
  }

  spec {
    replicas = 1
    selector {
      match_labels = {
        "app.kubernetes.io/name" = "coder-workspace"
      }
    }
    strategy {
      type = "Recreate"
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name" = "coder-workspace"
        }
      }
      spec {
        security_context {}

        node_selector = local.is_arm64 ? {
          "kubernetes.io/arch" = "arm64"
        } : null

        # kubernetes provider block name is singular: `toleration` (Block List).
        dynamic "toleration" {
          for_each = local.is_arm64 ? [1] : []
          content {
            key      = "kubernetes.io/arch"
            operator = "Equal"
            value    = "arm64"
            effect   = "NoSchedule"
          }
        }

        container {
          name              = "dev"
          image             = local.devcontainer_builder_image
          image_pull_policy = "Always"
          security_context {}

          dynamic "env" {
            for_each = local.envbuilder_env
            content {
              name  = env.key
              value = env.value
            }
          }

          # OPS-99 (CDE-4 §5) : clés des providers IA via secretKeyRef — la valeur ne
          # traverse JAMAIS l'état Terraform (résolution au runtime du pod). Secret rendu
          # par l'ExternalSecret kubernetes/postgresql/coder-ai-keys.yaml (ns coder, source
          # Vault secret/ai/coder-providers). Propagées par envbuilder au conteneur construit
          # (même mécanisme que CODER_AGENT_TOKEN, CDE-4 §5.1) puis héritées par le coder agent.
          dynamic "env" {
            for_each = toset(["OURANOS_API_KEY", "LIS_LAB_API_KEY"])
            content {
              name = env.value
              value_from {
                secret_key_ref {
                  name = "coder-ai-keys"
                  key  = env.value
                }
              }
            }
          }

          # Non secrète : URL de base du gateway ouranos1 (vLLM). Défaut du runbook CDE-4 §5,
          # en attente de l'arbitrage réseau LIS (CDE-4 §8(a)) ; le gateway est un job SLURM
          # dont le nœud peut dériver (CDE-4 §3 — risque de drift documenté).
          env {
            name  = "OURANOS_BASE_URL"
            value = "http://10.0.0.12:8000/v1"
          }

          resources {
            requests = {
              "cpu"    = "250m"
              "memory" = "512Mi"
            }
            limits = {
              "cpu"    = "${data.coder_parameter.cpu.value}"
              "memory" = "${data.coder_parameter.memory.value}Gi"
            }
          }
          volume_mount {
            mount_path = "/workspaces"
            name       = "workspaces"
            read_only  = false
          }
        }

        volume {
          name = "workspaces"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.workspaces.metadata.0.name
            read_only  = false
          }
        }

        affinity {
          pod_anti_affinity {
            preferred_during_scheduling_ignored_during_execution {
              weight = 1
              pod_affinity_term {
                topology_key = "kubernetes.io/hostname"
                label_selector {
                  match_expressions {
                    key      = "app.kubernetes.io/name"
                    operator = "In"
                    values   = ["coder-workspace"]
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}

resource "coder_agent" "main" {
  arch           = local.agent_arch
  os             = "linux"
  startup_script = <<-EOT
    set -e
    # OPS-99 (CDE-4 §5.3) : config opencode des providers IA (ouranos1 + chatlab).
    # Contenu identique à templates/opencode-workspace.json (repo coder-spike) ; les
    # tokens {env:...} sont substitués par opencode au chargement (substitution texte brut
    # avant parsing ; variable non définie -> chaîne vide). Heredoc quoted : aucune
    # expansion shell. User du workspace : jovyan (remoteUser du devcontainer coder-pilot).
    mkdir -p "$HOME/.config/opencode"
    cat > "$HOME/.config/opencode/opencode.json" <<'JSONEOF'
    {
      "$schema": "https://opencode.ai/config.json",
      "providers": {
        "ouranos1": {
          "name": "Ouranos1",
          "package": "@opencode/ai/providers/openai-compatible",
          "settings": {
            "baseURL": "{env:OURANOS_BASE_URL}",
            "apiKey": "{env:OURANOS_API_KEY}",
            "timeout": 1200000,
            "headerTimeout": 300000,
            "chunkTimeout": 180000
          },
          "models": {
            "default": {
              "name": "Ouranos GPU (stable slot)",
              "limit": {
                "context": 131072,
                "output": 16384
              },
              "capabilities": {
                "reasoning": {
                  "supported": true,
                  "effort": ["xhigh", "high", "low", "off"]
                }
              }
            },
            "qwen4-35b-a3b": {
              "name": "qwen4-35b-a3b",
              "limit": {
                "context": 131072,
                "output": 16384
              },
              "capabilities": {
                "reasoning": {
                  "supported": true,
                  "effort": ["xhigh", "high", "low", "off"]
                }
              }
            }
          }
        },
        "chatlab": {
          "name": "LIS Lab",
          "package": "@opencode/ai/providers/openai-compatible",
          "settings": {
            "baseURL": "https://chat.lis-lab.fr/api",
            "apiKey": "{env:LIS_LAB_API_KEY}",
            "timeout": 900000,
            "headerTimeout": 300000,
            "chunkTimeout": 120000
          },
          "models": {
            "lismodel1": {
              "name": "LIS model 1 (DeepSeek V4.1 Flash)",
              "limit": {
                "context": 1048576,
                "output": 16384
              }
            }
          }
        }
      }
    }
    JSONEOF
  EOT
  dir            = "/workspaces"

  env = {
    GIT_AUTHOR_NAME     = local.git_author_name
    GIT_AUTHOR_EMAIL    = local.git_author_email
    GIT_COMMITTER_NAME  = local.git_author_name
    GIT_COMMITTER_EMAIL = local.git_author_email
  }

  metadata {
    display_name = "CPU Usage"
    key          = "0_cpu_usage"
    script       = "coder stat cpu"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "RAM Usage"
    key          = "1_ram_usage"
    script       = "coder stat mem"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "Workspaces Disk"
    key          = "3_workspaces_disk"
    script       = "coder stat disk --path /workspaces"
    interval     = 60
    timeout      = 1
  }
}

module "code_server" {
  count    = data.coder_workspace.me.start_count
  source   = "registry.coder.com/coder/code-server/coder"
  version  = "1.6.0"
  agent_id = coder_agent.main.id
  folder   = "/workspaces"
}

module "jetbrains_gateway" {
  count          = data.coder_workspace.me.start_count
  source         = "registry.coder.com/coder/jetbrains-gateway/coder"
  agent_id       = coder_agent.main.id
  folder         = "/workspaces"
  arch           = local.agent_arch
  jetbrains_ides = ["IU"]
  default        = "IU"
}

resource "coder_metadata" "container_info" {
  count       = data.coder_workspace.me.start_count
  resource_id = coder_agent.main.id
  item {
    key   = "workspace image"
    value = local.devcontainer_builder_image
  }
  item {
    key   = "git url"
    value = local.repo_url
  }
  item {
    key   = "workspace node"
    value = data.coder_parameter.workspace_node.value
  }
}
