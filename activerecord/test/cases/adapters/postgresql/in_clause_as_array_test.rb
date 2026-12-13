# frozen_string_literal: true

require "cases/helper"
require "models/author"
require "models/comment"
require "models/post"
require "models/cpk"

class PostgresqlInClauseAsArrayTest < ActiveRecord::PostgreSQLTestCase
  fixtures :authors, :author_addresses, :comments, :posts

  class Thing < ActiveRecord::Base
    self.table_name = "postgresql_in_clause_things"

    enum :status, { draft: 0, live: 1, gone: 2 }
    serialize :settings, coder: JSON
  end

  VALUES = {
    small: [1, 3, 70_000],
    big: [2**40 + 1, 2**40 + 3],
    name: ["one, \"two\" {3} \\ 'four'", "three"],
    body: ["NULL", "null"],
    price: [BigDecimal("1.5"), 3.5],
    ratio: [0.5, 2.5],
    flag: [true, false],
    day: [Date.new(2024, 1, 1), Date.new(2024, 1, 3)],
    seen_at: [Time.utc(2024, 5, 6, 7, 8, 9, 123456), Time.utc(2024, 5, 6, 7, 8, 11, 123456)],
    uid: ["00000000-0000-0000-0000-000000000001", "00000000-0000-0000-0000-000000000003"],
    data: ["\x00\xFFone".b, "\x00\xFFthree".b],
    ip: ["10.0.0.1", "10.0.0.3"],
    doc: [{ "a" => 1 }, { "a" => 3 }],
    mood: ["sad", "happy"],
    status: [:draft, "gone"],
    span: [1.day, 3.days],
    settings: [{ "k" => 1 }, { "k" => 3 }],
  }.freeze

  def setup
    @connection = ActiveRecord::Base.lease_connection
    @connection.transaction do
      @connection.create_enum("in_clause_mood", ["sad", "ok", "happy"])
      @connection.create_table("postgresql_in_clause_things", force: true) do |t|
        t.integer :small, limit: 2
        t.bigint :big
        t.string :name
        t.text :body
        t.decimal :price, precision: 10, scale: 2
        t.float :ratio
        t.boolean :flag
        t.date :day
        t.datetime :seen_at
        t.uuid :uid
        t.binary :data
        t.inet :ip
        t.jsonb :doc
        t.enum :mood, enum_type: :in_clause_mood
        t.integer :status
        t.interval :span
        t.string :settings
      end
    end

    @things = [
      Thing.create!(small: 1, big: 2**40 + 1, name: VALUES[:name].first, body: "NULL", price: 1.5, ratio: 0.5, flag: true,
        day: VALUES[:day].first, seen_at: VALUES[:seen_at].first, uid: VALUES[:uid].first, data: VALUES[:data].first,
        ip: "10.0.0.1", doc: { "a" => 1 }, mood: "sad", status: :draft, span: 1.day, settings: { "k" => 1 }),
      Thing.create!(small: 2, big: 2**40 + 2, name: "two", body: "", price: 2.5, ratio: 1.5, flag: false,
        day: Date.new(2024, 1, 2), seen_at: Time.utc(2024, 5, 6, 7, 8, 10), uid: "00000000-0000-0000-0000-000000000002",
        data: "two".b, ip: "10.0.0.2", doc: { "a" => 2 }, mood: "ok", status: :live, span: 2.days, settings: { "k" => 2 }),
      Thing.create!(small: 3, big: 2**40 + 3, name: "three", body: "null", price: 3.5, ratio: 2.5, flag: true,
        day: VALUES[:day].last, seen_at: VALUES[:seen_at].last, uid: VALUES[:uid].last, data: VALUES[:data].last,
        ip: "10.0.0.3", doc: { "a" => 3 }, mood: "happy", status: :gone, span: 3.days, settings: { "k" => 3 }),
      Thing.create!,
    ]
  end

  teardown do
    @connection.drop_table "postgresql_in_clause_things", if_exists: true
    @connection.drop_enum "in_clause_mood", if_exists: true
  end

  def test_in_list_is_an_in_clause_by_default
    assert_not_predicate ActiveRecord::ConnectionAdapters::PostgreSQLAdapter, :in_clause_as_array?

    assert_match(/"posts"."id" IN \(1, 2, 3\)\z/, Post.where(id: [1, 2, 3]).to_sql)
    assert_match(/"posts"."id" NOT IN \(1, 2, 3\)\z/, Post.where.not(id: [1, 2, 3]).to_sql)
  end

  def test_in_list_is_compared_with_an_array
    with_in_clause_as_array do
      assert_match(/"posts"."id" = ANY \('\{1,2,3\}'\)\z/, Post.where(id: [1, 2, 3]).to_sql)
      assert_equal [1, 2, 3], Post.where(id: [1, 2, 3]).order(:id).pluck(:id)
      assert_equal [1, 2, 3], Post.where(id: Post.find(1, 2, 3)).order(:id).pluck(:id)
    end
  end

  def test_not_in_list_is_compared_with_an_array
    with_in_clause_as_array do
      assert_match(/"posts"."id" <> ALL \('\{1,2,3\}'\)\z/, Post.where.not(id: [1, 2, 3]).to_sql)
      assert_equal Post.pluck(:id).sort - [1, 2, 3], Post.where.not(id: [1, 2, 3]).order(:id).pluck(:id)
    end
  end

  def test_array_is_a_single_bind
    skip unless @connection.prepared_statements?

    with_in_clause_as_array do
      payloads = []
      subscriber = ->(event) { payloads << event.payload unless event.payload[:name] == "SCHEMA" }
      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { Post.where(id: [1, 2, 3]).load }

      assert_match(/"posts"."id" = ANY \(\$1\)\z/, payloads.first[:sql])
      assert_equal ["id"], payloads.first[:binds].map(&:name)
      assert_equal ["{1,2,3}"], payloads.first[:type_casted_binds]
    end
  end

  def test_statement_does_not_depend_on_the_number_of_values
    skip unless @connection.prepared_statements?

    with_in_clause_as_array do
      statements = capture_sql do
        Post.where(id: [1, 2]).load
        Post.where(id: [1, 2, 3, 4, 5]).load
      end

      assert_equal 1, statements.uniq.size
    end
  end

  def test_statement_is_prepared_once
    skip unless @connection.prepared_statements?

    with_in_clause_as_array do
      Post.where(id: [1, 2]).load

      assert_no_difference -> { @connection.select_value("SELECT count(*) FROM pg_prepared_statements") } do
        Post.where(id: [3, 4, 5]).load
        Post.where(id: (1..500).to_a).load
      end
    end
  end

  def test_list_longer_than_the_bind_limit_is_still_a_bind
    skip unless @connection.prepared_statements?

    ids = (1..70_000).to_a
    assert_operator ids.size, :>, @connection.send(:bind_params_length)

    with_in_clause_as_array do
      assert_queries_match(/"posts"."id" = ANY \(\$1\)\z/) do
        assert_equal Post.count, Post.where(id: ids).count
      end
    end
  end

  def test_unprepared_statement
    with_in_clause_as_array do
      @connection.unprepared_statement do
        assert_queries_match(/"posts"."id" = ANY \('\{1,2,3\}'\)/) do
          assert_equal [1, 2, 3], Post.where(id: [1, 2, 3]).order(:id).pluck(:id)
        end
      end
    end
  end

  def test_nil_in_list
    with_in_clause_as_array do
      assert_match(/\("postgresql_in_clause_things"."small" = ANY \('\{1,3\}'\) OR "postgresql_in_clause_things"."small" IS NULL\)\z/, Thing.where(small: [1, 3, nil]).to_sql)
      assert_equal @things.values_at(0, 2, 3), Thing.where(small: [1, 3, nil]).order(:id)
      assert_equal [@things[1]], Thing.where.not(small: [1, 3, nil])
      assert_equal [@things[1]], Thing.where.not(small: [1, 3])
    end
  end

  def test_empty_and_single_value_lists_are_not_arrays
    with_in_clause_as_array do
      assert_match(/WHERE 1=0\z/, Post.where(id: []).to_sql)
      assert_match(/"posts"."id" = 1\z/, Post.where(id: [1]).to_sql)
      assert_match(/"posts"."id" IS NULL\z/, Post.where(id: [nil]).to_sql)
    end
  end

  def test_list_without_serializable_values
    with_in_clause_as_array do
      assert_match(/"small" IN \(NULL\)\z/, Thing.where(small: [70_000, 80_000]).to_sql)
      assert_match(/"small" NOT IN \(NULL\)\z/, Thing.where.not(small: [70_000, 80_000]).to_sql)
      assert_empty Thing.where(small: [70_000, 80_000])
    end
  end

  def test_range_in_list
    with_in_clause_as_array do
      assert_equal [1, 2, 3, 5, 6], Post.where(id: [1, 2, 3, 5..6]).order(:id).pluck(:id)
    end
  end

  VALUES.each do |column, values|
    define_method("test_#{column}_list_matches_the_same_rows") do
      relations = [
        -> { Thing.where(column => values) },
        -> { Thing.where.not(column => values) },
        -> { Thing.where(column => values + [nil]) },
      ]

      relations.each do |relation|
        expected = relation.call.order(:id).pluck(:id)
        assert_no_match(/ANY|ALL/, relation.call.to_sql)

        with_in_clause_as_array do
          assert_match(/ANY|ALL/, relation.call.to_sql)
          assert_equal expected, relation.call.order(:id).pluck(:id)
          @connection.unprepared_statement do
            assert_equal expected, relation.call.order(:id).pluck(:id)
          end
        end
      end

      assert_equal [@things[0].id, @things[2].id], Thing.where(column => values).order(:id).pluck(:id) unless column == :flag
    end
  end

  def test_value_that_is_an_array_is_rejected
    with_in_clause_as_array do
      assert_raises(TypeError) { @connection.in_clause_array([1, [2, 3]]) }
    end
  end

  def test_preload
    with_in_clause_as_array do
      assert_queries_match(/"comments"."post_id" = ANY \(/, count: 1) do
        posts = Post.where(id: [1, 2, 4]).preload(:comments).order(:id).to_a
        assert_equal [1, 2, 4].map { |id| Comment.where(post_id: id).count }, posts.map { |post| post.comments.size }
      end

      assert_queries_match(/"authors"."id" = ANY \(/, count: 1) do
        Post.where(id: [1, 3, 4]).includes(:author).to_a
      end
    end
  end

  def test_find
    with_in_clause_as_array do
      assert_queries_match(/"posts"."id" = ANY \(/) do
        assert_equal [1, 2], Post.find([1, 2]).map(&:id).sort
      end
      assert_raises(ActiveRecord::RecordNotFound) { Post.find([1, 0]) }
    end
  end

  def test_update_all_and_delete_all
    with_in_clause_as_array do
      assert_queries_match(/\AUPDATE .* = ANY \(/) do
        assert_equal 2, Thing.where(small: [1, 3]).update_all(name: "updated")
      end
      assert_queries_match(/\ADELETE .* <> ALL \(/) do
        assert_equal 1, Thing.where.not(small: [1, 3]).delete_all
      end
      assert_equal ["updated"], Thing.where.not(small: nil).distinct.pluck(:name)
    end
  end

  def test_where_clause_is_still_an_in_predicate
    with_in_clause_as_array do
      relation = Post.where(id: [1, 2, 3])

      assert_equal Post.count, relation.unscope(where: :id).count
      assert_equal [4, 5], relation.rewhere(id: [4, 5]).order(:id).pluck(:id)
      assert_equal [1, 2, 3, 4], relation.or(Post.where(id: 4)).order(:id).pluck(:id)
      assert_equal [2, 3], relation.and(Post.where(id: [2, 3, 4])).order(:id).pluck(:id)
      assert_equal [2, 3], relation.merge(Post.where(id: [2, 3])).order(:id).pluck(:id)
      assert_equal relation.invert_where.to_sql, Post.where.not(id: [1, 2, 3]).to_sql
      assert_equal({ "id" => [1, 2, 3] }, Post.where(id: [1, 2, 3]).where_values_hash)
    end
  end

  def test_composite_key_list_is_unchanged
    sql = Cpk::Book.where([:author_id, :id] => [[1, 2], [3, 4]]).to_sql

    with_in_clause_as_array do
      assert_equal sql, Cpk::Book.where([:author_id, :id] => [[1, 2], [3, 4]]).to_sql
    end
  end

  def test_query_cache
    with_in_clause_as_array do
      Post.cache do
        assert_queries_count(2) do
          assert_equal [1, 2], Post.where(id: [1, 2]).order(:id).pluck(:id)
          assert_equal [1, 2], Post.where(id: [1, 2]).order(:id).pluck(:id)
          assert_equal [1, 3], Post.where(id: [1, 3]).order(:id).pluck(:id)
          assert_equal [1, 3], Post.where(id: [1, 3]).order(:id).pluck(:id)
        end
      end
    end
  end

  def test_association_scope_with_a_list
    with_in_clause_as_array do
      author = authors(:david)
      expected = author.posts.where(id: [1, 2]).order(:id).to_a

      2.times do
        assert_equal expected, Author.find(author.id).posts.where(id: [1, 2]).order(:id).to_a
      end
    end
  end

  def test_explain
    with_in_clause_as_array do
      assert_match(/ANY/, Post.where(id: [1, 2, 3]).explain.inspect)
    end
  end

  private
    def with_in_clause_as_array
      ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.in_clause_as_array = true
      yield
    ensure
      ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.in_clause_as_array = false
    end
end
