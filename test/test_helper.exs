# Tests against a real router are opt-in. See README "Running integration tests".
ExUnit.start(exclude: [:integration, :ssl_integration, :legacy_integration])
