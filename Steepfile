# frozen_string_literal: true

# Checks lib/ against sig/: what script/generate_rbs makes from the RBS comments in lib/,
# and sig/patron/ext.rbs for what the C extension defines
target :lib do
  signature 'sig'
  check 'lib'

  library 'uri', 'openssl', 'pathname'
end
