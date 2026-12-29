# Tests tagged :serial need a real serial device (e.g. a tty0tty pair), see
# test/acu_shutdown_test.exs. Run them with `mix test --include serial`.
ExUnit.start(exclude: [:serial])
