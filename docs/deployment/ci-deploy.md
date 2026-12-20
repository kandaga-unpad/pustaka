# CI & Manual Deployment

VOILE has **no automated build or deploy pipeline for the application**. The
only automated pipeline in the repository deploys this documentation site.
Application deployments are **manual and script-based**, using the Podman
scripts described in the [Deployment Overview](index.md).

## Automated pipeline: MkDocs documentation

The single GitHub Actions workflow is
[`.github/workflows/deploy-mkdocs.yml`](https://github.com/your-org/voile/blob/main/.github/workflows/deploy-mkdocs.yml):

- **Trigger**: every push to `main`.
- **Job**: `deploy` on `ubuntu-latest`.
- **Steps**:
  1. Checkout (with submodules)
  2. Set up Python 3.x
  3. `pip install mkdocs mkdocs-material mkdocs-mermaid2-plugin mkdocs-exclude`
  4. `mkdocs build`
  5. Publish `./site` to the `gh-pages` branch via
     `peaceiris/actions-gh-pages`, using the built-in `GITHUB_TOKEN`
     (permission: `contents: write`).

There is nothing to configure — no repository secrets are required, since the
workflow uses the built-in `GITHUB_TOKEN`. The published site is served from
the `gh-pages` branch (e.g. via GitHub Pages).

## Application deployment: manual

To deploy or update the application itself:

1. Commit and push your changes to the repository.
2. On the production server, run one of the update scripts:

    ```bash
    ./scripts/update_simple.sh   # safe update with automatic rollback
    ./scripts/update_full.sh     # safe update + database backup first
    ```

3. For a first deployment use:

    ```bash
    ./scripts/deploy.sh          # or ./scripts/deploy_background.sh bg
    ```

The update scripts sync the checkout to `origin/main` (`scripts/sync_repo.sh`:
fetch + reset --hard with a recovery ref), build a new image from the
`Containerfile`, test migrations against the new image, swap containers,
health-check, and roll back automatically on failure. There is no
push-to-main trigger for application deploys — the scripts must be run
manually on the server.

See [Deployment Overview](index.md) for the complete script reference, rollback
commands (`./scripts/manage.sh rollback` / `rollback-to`), and environment file
setup.

## Notes

- Do not look for `ci.yml`, registry-push workflows, or Kubernetes manifests in
  this repository — they do not exist. Deployment targets are Podman pods,
  not k3s/Kubernetes.
- If you add an automated build/deploy pipeline later, document it here and
  update the [Deployment Overview](index.md) accordingly.
