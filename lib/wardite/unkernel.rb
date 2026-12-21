# frozen_string_literal: true

require_relative "unkernel/version"
require_relative "unkernel/session"

module Wardite
  module Unkernel
    def self.boot(**options)
      vm = Session.new(**options, commands: true).start
      return vm unless block_given?

      begin
        yield vm
      ensure
        vm.shutdown
      end
    end
  end
end
