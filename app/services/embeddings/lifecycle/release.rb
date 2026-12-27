# frozen_string_literal: true

# One deployment decision for the entire database. An application name
# identifies a connected process, not dormant jobs, future connections or
# external writers. Those require a separate deployment confirmation.
# Entry point: installed?, call, blocker
module Embeddings
  class Lifecycle
    module Release
      MARKER = "#{Register::PREFIX}:installed".freeze

      module_function

      # Read once on boot, outside the standard index paths. Once an order
      # has been approved, loss of deployment configuration must not send
      # the organisation back to an old index.
      def installed?
        return @installed if defined?(@installed)

        @installed = Lalabase::Deployment.embedding_version.present? || SystemSetting.exists?(key: MARKER)
      end

      def remember!
        SystemSetting.insert({ key: MARKER, value: '1' }, unique_by: :key)
      end

      def call = blocker.nil?

      # Show only the first failed check. The same short circuit applies
      # on the request path and in the local, read-only diagnostic.
      def blocker
        version = Lalabase::Deployment.embedding_version
        return Lalabase::Deployment.embedding_blocker || :release_missing unless version
        return :installation unless installed?
        return :demo if Lalabase::Demo.enabled? || Lalabase::Demo.marked?
        return :source_hooks unless secured?

        :clients unless uniform?(version)
      end

      def secured?
        return false unless ActiveStorage::Blob < EmbeddingSourceBlob && protected_relations?(ActiveStorage::Blob, EmbeddingSourceBlob::Writes)

        [ActionText::RichText, ActiveStorage::Attachment].all? do |part|
          part < EmbeddingSourcePart && protected_relations?(part, SourceChanges::PartWrites)
        end && SourceChanges::Tree::NODES.each_key.all? do |name|
          model = name.constantize
          model < EmbeddingSource && protected_relations?(model, SourceChanges::BulkWrites)
        end
      end

      def protected_relations?(model, extension)
        EmbeddingSource::RELATIONS.all? { |type| model.relation_delegate_class(type) < extension } &&
          model.relation_delegate_class(ActiveRecord::Associations::CollectionProxy) < SourceChanges::BulkWrites::Proxy
      end

      # Check again under the command lock and immediately before each
      # request. PostgreSQL can cache activity for the whole transaction.
      # One client is left out by the name it announces: pg_dump only reads.
      # The nightly backup (ops/backup, another role) must not close the gate,
      # pause a build and take the semantic search away while it runs. Every
      # other unmarked session needs a separate reporting role.
      # A separate reporting login must have no actual write permissions
      # or privileged memberships. An older application always counts.
      def uniform?(version)
        ApplicationRecord.uncached do
          connection = ApplicationRecord.connection
          role = ENV['LALABASE_EMBEDDING_REPORTING_ROLE'].presence
          connection.execute('SELECT pg_stat_clear_snapshot()')
          connection.select_value(<<~SQL.squish)
            WITH readers AS (
              SELECT r.oid FROM pg_catalog.pg_roles r
              WHERE r.rolname::text = #{connection.quote(role)}
                AND NOT (r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls)
                AND NOT has_database_privilege(r.oid, current_database(), 'CREATE')
                AND NOT EXISTS (
                  SELECT FROM pg_catalog.pg_auth_members m
                  WHERE m.member = r.oid AND (m.admin_option OR m.roleid <> 'pg_read_all_data'::regrole)
                )
                AND NOT EXISTS (
                  SELECT FROM pg_catalog.pg_namespace n WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
                    AND (n.nspowner = r.oid OR has_schema_privilege(r.oid, n.oid, 'CREATE'))
                )
                AND NOT EXISTS (
                  SELECT FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                  WHERE c.relkind IN ('r', 'p', 'f', 'm', 'v', 'S') AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
                    AND (c.relowner = r.oid OR CASE WHEN c.relkind = 'S'
                      THEN has_sequence_privilege(r.oid, c.oid, 'USAGE, UPDATE')
                      ELSE has_table_privilege(r.oid, c.oid,
                        CASE WHEN current_setting('server_version_num')::integer >= 170000
                          THEN 'DELETE, TRUNCATE, TRIGGER, MAINTAIN' ELSE 'DELETE, TRUNCATE, TRIGGER' END)
                        OR has_any_column_privilege(r.oid, c.oid, 'INSERT, UPDATE, REFERENCES')
                    END)
                )
            )
            SELECT COALESCE(bool_and(application_name IS NOT DISTINCT FROM #{connection.quote("lalabase:#{version}")}), false)
            FROM pg_catalog.pg_stat_activity
            WHERE datname = current_database() AND (backend_type = 'client backend' OR backend_type IS NULL)
              AND COALESCE(application_name, '') <> 'pg_dump'
              AND (application_name LIKE 'lalabase:%' OR NOT EXISTS (SELECT FROM readers WHERE readers.oid = usesysid))
          SQL
        end
      end
    end
  end
end
