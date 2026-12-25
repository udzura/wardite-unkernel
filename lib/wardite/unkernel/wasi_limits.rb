# frozen_string_literal: true

module Wardite
  module Unkernel
    # Limits for the single-memory Preview 1 command profile. The controller
    # checks initial allocations before the worker instantiates the module.
    # Wardite still validates the Wasm and resolves all import signatures.
    module WasiLimits
      PAGES = 4096
      TABLE = 262144
    end
  end
end
