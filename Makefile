.PHONY: \
	all \
	build \
	build-docs \
	db-setup \
	deps-get \
	format \
	format-check \
	lint \
	test

all: build db-setup format-check lint test

build:
	mix compile --force --warnings-as-errors
	mix docs --proglang elixir

build-docs:
	mix docs --proglang elixir

# Creates the database only. The package runs its own migrations when it starts.
db-setup:
	mix ecto.create

deps-get:
	mix deps.get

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
