CHARTS := krateo-tenant krateo-tenant-portal krateo-tenant-composition-page krateo-saas-installer krateo-capability-roles krateo-tag-governance krateo-scheduled-export krateo-secret-stores
REGISTRY := ghcr.io/krateo-platformops/krateo-saas

.PHONY: lint template package push clean

# Lint all charts. A chart that refuses to render at its defaults ships ci/lint-values.yaml, used here and in CI.
lint:
	@for chart in $(CHARTS); do \
		echo "Linting $$chart..."; \
		v=; [ ! -f charts/$$chart/ci/lint-values.yaml ] || v="-f charts/$$chart/ci/lint-values.yaml"; helm lint --strict charts/$$chart $$v || exit 1; \
	done

# Template all charts (dry-run)
template:
	@for chart in $(CHARTS); do \
		echo "Templating $$chart..."; \
		v=; [ ! -f charts/$$chart/ci/lint-values.yaml ] || v="-f charts/$$chart/ci/lint-values.yaml"; helm template test charts/$$chart $$v > /dev/null || exit 1; \
	done

# Package all charts
package:
	@mkdir -p dist
	@for chart in $(CHARTS); do \
		echo "Packaging $$chart..."; \
		helm package charts/$$chart -d dist/; \
	done

# Charts are published only by CI: .github/workflows/release.yaml pushes them, on a `v*` release tag, through
# krateo-platformops/.github's chart-push action, which survives GHCR's tag read-after-write race onto the
# same digest and keeps registry credentials off the command line (krateo-blueprints/charts PUBLISHING.md
# rule 14). That action runs only inside GitHub Actions, so a local push could only be a bare one: this
# target refuses, saying where publishing happens, instead of pushing. `make package` still builds the
# archives locally.
push:
	@echo "make push: refused. Charts are published only by CI: .github/workflows/release.yaml, on a v* release tag, through krateo-platformops/.github's chart-push action (krateo-blueprints/charts PUBLISHING.md rule 14). Tag a release to publish; 'make package' builds the archives locally." >&2
	@exit 1

# Update dependencies
deps:
	@for chart in $(CHARTS); do \
		echo "Updating deps for $$chart..."; \
		helm dependency update charts/$$chart || exit 1; \
	done

clean:
	rm -rf dist/
	@for chart in $(CHARTS); do \
		rm -rf charts/$$chart/charts/; \
	done
