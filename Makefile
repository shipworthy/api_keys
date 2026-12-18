.PHONY: \
	all \
	build \
	build-docs \
	db-setup \
	deps-get \
	format \
	format-check \
	hex-pm-preview \
	hex-pm-publish \
	hex-pm-publish-doc \
	hex-pm-revert \
	lint \
	test \
	test-adapters \
	test-postgres \
	test-sqlite

# Targets share one build tree per adapter, so concurrent targets would clobber each
# other's compile.
.NOTPARALLEL:

# The database every target runs against: postgres or sqlite.
API_KEYS_ADAPTER ?= postgres
export API_KEYS_ADAPTER

# The adapter is compiled in, and Mix does not notice when it changes through an
# environment variable. Each adapter therefore builds in its own directory, so a run on one
# never leaves the other, or the default _build that bare mix commands use, compiled for the
# wrong database.
MIX_BUILD_ROOT := _build/$(API_KEYS_ADAPTER)
export MIX_BUILD_ROOT

all: build build-docs db-setup format-check lint test

build:
	mix compile --force --warnings-as-errors

build-docs:
	mix docs --proglang elixir

# Creates the database only. The package runs its own migrations when it starts.
db-setup:
	mix ecto.create

deps-get:
	mix deps.get

# A dry run: builds the tarball and prints its contents, publishing nothing.
hex-pm-preview:
	mix hex.publish --dry-run

hex-pm-publish:
	mix hex.publish

hex-pm-publish-doc:
	mix hex.publish docs

hex-pm-revert:
	mix hex.publish --revert $(PUBLISHED_VERSION)

format:
	mix format

format-check:
	mix format --check-formatted

lint:
	mix credo --all --strict
	mix hex.outdated || true
	mix hex.audit

test:
	MIX_ENV=test mix compile --force --warnings-as-errors
	mix test --trace --cover --warnings-as-errors

test-postgres:
	$(MAKE) db-setup test API_KEYS_ADAPTER=postgres

test-sqlite:
	$(MAKE) db-setup test API_KEYS_ADAPTER=sqlite

test-adapters: test-postgres test-sqlite
