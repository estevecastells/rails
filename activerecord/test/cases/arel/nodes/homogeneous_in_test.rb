# frozen_string_literal: true

require_relative "../helper"
require "active_record/type_caster/map"
require "active_model"
require "arel/collectors/substitute_binds"

class Arel::Nodes::HomogeneousInTest < Arel::Test
  test "in" do
    table = Arel::Table.new name: :users, type_caster: fake_pg_caster

    expr = Arel::Nodes::HomogeneousIn.new(["Bobby", "Robert"], table[:name], :in)

    assert_like %{
      "users"."name" IN (?, ?)
    }, expr.to_sql
  end

  test "custom attribute node" do
    table = Arel::Table.new name: :users, type_caster: fake_pg_caster

    node = TypedNode.new("COALESCE",
                         [table[:nickname], table[:name]],
                         STRING_TYPE
                        )
    expr = Arel::Nodes::HomogeneousIn.new(["Bobby", "Robert"], node, :in)

    assert_like %{
      COALESCE("users"."nickname", "users"."name") IN (?, ?)
    }, expr.to_sql
  end

  test "fetch_attribute yields the attribute" do
    table = Arel::Table.new name: :users, type_caster: fake_pg_caster

    expr = Arel::Nodes::HomogeneousIn.new(["Bobby", "Robert"], table[:name], :in)

    fetched = []
    expr.fetch_attribute { |attribute| fetched << attribute }

    assert_equal [table[:name]], fetched
  end

  test "fetch_attribute yields nothing for an attribute node that is a function" do
    table = Arel::Table.new name: :users, type_caster: fake_pg_caster

    node = TypedNode.new("COALESCE",
                         [table[:nickname], table[:name]],
                         STRING_TYPE
                        )
    expr = Arel::Nodes::HomogeneousIn.new(["Bobby", "Robert"], node, :in)

    fetched = []

    assert_nil expr.fetch_attribute { |attribute| fetched << attribute }
    assert_empty fetched
  end

  test "PostgreSQL binds the values as one array when the connection asks for it" do
    connection = Arel::Table.engine.lease_connection
    visitor = Arel::Visitors::PostgreSQL.new(connection)
    name = Arel::Table.new(name: :users, type_caster: fake_pg_caster)[:name]
    included = Arel::Nodes::HomogeneousIn.new(["Bobby", "Robert"], name, :in)
    excluded = included.invert

    assert_equal %("users"."name" IN ($1, $2)), visitor.accept(included, Arel::Collectors::SQLString.new).value
    assert_equal %("users"."name" NOT IN ($1, $2)), visitor.accept(excluded, Arel::Collectors::SQLString.new).value

    connection.in_clause_as_array = true

    assert_equal %("users"."name" = ANY ($1)), visitor.accept(included, Arel::Collectors::SQLString.new).value
    assert_equal %("users"."name" <> ALL ($1)), visitor.accept(excluded, Arel::Collectors::SQLString.new).value
    assert_equal %("users"."name" = ANY ('{Bobby,Robert}')), visitor.accept(included, Arel::Collectors::SubstituteBinds.new(connection)).value
  ensure
    connection.in_clause_as_array = false
  end

  test "PostgreSQL can prepare a statement with the values as one array" do
    connection = Arel::Table.engine.lease_connection
    visitor = Arel::Visitors::PostgreSQL.new(connection)
    node = Arel::Nodes::HomogeneousIn.new(["Bobby", "Robert"], Arel::Table.new(name: :users, type_caster: fake_pg_caster)[:name], :in)

    collector = Arel::Collectors::SQLString.new
    collector.preparable = true
    visitor.accept(node, collector)
    assert_equal false, collector.preparable

    connection.in_clause_as_array = true

    collector = Arel::Collectors::SQLString.new
    collector.preparable = true
    visitor.accept(node, collector)
    assert_equal true, collector.preparable
  ensure
    connection.in_clause_as_array = false
  end

  private
    STRING_TYPE = ActiveModel::Type::String.new.freeze

    # this is a named function that also has a data type
    class TypedNode < Arel::Nodes::NamedFunction
      attr_reader :type_caster

      def initialize(name, expr, type)
        super(name, expr)
        @type_caster = type
      end
    end

    # map that converts attribute names to a caster
    def fake_pg_caster
      Object.new.tap do |caster|
        def caster.type_for_attribute(attr_name)
          STRING_TYPE
        end
      end
    end
end
