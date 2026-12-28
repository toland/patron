# frozen_string_literal: true

# Checks lib/ against sig/: what script/generate_types makes from the YARD comments in lib/, and
# sig/patron/ for what YARD can not say
target :lib do
  signature 'sig'
  check 'lib'

  library 'uri', 'openssl', 'pathname'
end
