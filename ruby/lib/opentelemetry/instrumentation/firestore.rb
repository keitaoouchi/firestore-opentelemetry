# frozen_string_literal: true

require 'opentelemetry'
require 'opentelemetry-instrumentation-base'

module OpenTelemetry
  module Instrumentation
    # OpenTelemetry instrumentation for google-cloud-firestore.
    #
    # The public surface is deliberately small: the options passed to `c.use`,
    # and the context attribute helpers defined in this module.
    module Firestore
      extend self

      CURRENT_ATTRIBUTES = Context.create_key('firestore-attributes')
      EMPTY_ATTRIBUTES = {}.freeze
      private_constant :CURRENT_ATTRIBUTES, :EMPTY_ATTRIBUTES

      # Returns the attributes hash carried by the given context, or by the
      # current context if none is given. Empty outside of with_attributes.
      def attributes(context = nil)
        context ||= Context.current
        context.value(CURRENT_ATTRIBUTES) || EMPTY_ATTRIBUTES
      end

      # Returns a new context whose attributes are the parent's merged with
      # `attributes`. It does not activate the context; pass it to
      # Context.with_current or Context.attach. Useful for carrying attributes
      # across threads or into background jobs.
      def context_with_attributes(attributes, parent_context: Context.current)
        parent_context.set_value(CURRENT_ATTRIBUTES, attributes(parent_context).merge(attributes).freeze)
      end

      # Adds `attributes` to every Firestore span started inside the block.
      # Nested calls merge with the outer attributes, and the previous set is
      # restored when the block exits. User-supplied attributes take precedence
      # over the ones the instrumentation generates.
      #
      #   Firestore.with_attributes('app.tenant_id' => tenant.id) do
      #     db.doc("users/#{id}").get
      #   end
      #
      # The attributes / context_with_attributes / with_attributes trio mirrors
      # Redis, Helpers::Sql and Common::HTTP::ClientContext in opentelemetry-ruby-contrib.
      def with_attributes(attributes)
        Context.with_current(context_with_attributes(attributes)) do |context|
          yield attributes(context), context
        end
      end
    end
  end
end

require_relative 'firestore/version'
require_relative 'firestore/span_recorder'
require_relative 'firestore/patch'
require_relative 'firestore/instrumentation'
