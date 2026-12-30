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
