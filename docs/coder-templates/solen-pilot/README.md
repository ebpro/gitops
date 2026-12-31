---
display_name: Solen envbuilder pilot
---

# Solen envbuilder pilot (CDE-3)

Envbuilder-based devcontainer workspace template (no Docker daemon in the
workspace — DP4-a). Clones the `repo` parameter (default:
https://github.com/ebpro/coder-pilot), builds its `devcontainer.json` with
envbuilder (pinned 1.3.0), and runs the result as a Kubernetes pod in the
`coder` namespace (in-cluster auth via the Coder ServiceAccount).

Provisioned resources: PVC `/workspaces` (local-path) + Deployment running
the envbuilder build, then the Coder agent inside the built devcontainer.

## v2 additions

### IDEs (registry modules)

- **code-server** — VS Code in the browser, app slug `code-server`
  (`registry.coder.com/coder/code-server/coder`, pinned `1.6.0`,
  folder `/workspaces`).
- **JetBrains Gateway** — one-click Gateway button
  (`registry.coder.com/coder/jetbrains-gateway/coder`, unpinned — see
  PROVENANCE), IDE list restricted to **IntelliJ IDEA Ultimate (`IU`)**,
  default `IU`, folder `/workspaces`. `IU` is the only IntelliJ IDEA
  supported by the module (IntelliJ IDEA Community `IC` is not in the
  module's product-code list). Both modules use the workspace arch
  (`amd64` by default, `arm64` when `workspace_node=lima-arm64`).

### Node selection — parameter `workspace_node`

Dropdown parameter, `compute-lsis-2` (default) or `lima-arm64`:

- `compute-lsis-2` → no explicit selector; the pod lands on the amd64 node
  (lima is tainted `kubernetes.io/arch=arm64:NoSchedule`, so amd64-only pods
  cannot schedule there).
- `lima-arm64` → the Deployment pod template gets
  `nodeSelector: {kubernetes.io/arch: arm64}` and a toleration for the
  `kubernetes.io/arch=arm64:NoSchedule` taint, and the Coder agent + IDE
  modules switch to `arch = arm64` (the envbuilder image and the
  devcontainer image are multi-arch).

The PVC (`/workspaces`, local-path, `WaitForFirstConsumer`) carries **no**
node selector — binding follows the pod's node. Note: the local-path
provisioner is a single-replica Deployment on `compute-lsis-2`, so PVC
provisioning on `lima-k3s-agent` is not guaranteed; a Pending PVC there is
the known risk, not a template bug.

## Parameters

| Parameter | Default | Notes |
|---|---|---|
| `cpu` | `2` | CPU limit (cores) |
| `memory` | `4` | Memory limit (GiB) |
| `workspaces_volume_size` | `10` | `/workspaces` PVC size (GiB), immutable |
| `repo` | `https://github.com/ebpro/coder-pilot` | devcontainer.json at root |
| `workspace_node` | `compute-lsis-2` | `compute-lsis-2` or `lima-arm64` |
| `fallback_image` | `codercom/enterprise-base:ubuntu` | if devcontainer build fails |
| `devcontainer_builder` | `ghcr.io/coder/envbuilder:1.3.0` | pinned, never `:latest` |
