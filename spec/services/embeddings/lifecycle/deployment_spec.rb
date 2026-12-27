# frozen_string_literal: true

require_relative 'operations_support'

RSpec.describe Embeddings::Lifecycle, 'deployment', :ci_guard, :chat_wire, :real_transactions do
  include_context 'verified operations'

  let(:gate) { described_class::Release }
  let(:version) { 'a' * 40 }

  def tagged(tag = version, &)
    named("lalabase:#{tag}", &)
  end

  def named(name)
    previous = db.select_value('SHOW application_name')
    db.execute("SET application_name = #{db.quote(name)}")
    yield
  ensure
    db.execute("SET application_name = #{db.quote(previous)}")
  end

  # Another client of the database, connected under `name` while the block runs.
  def beside(name)
    ready = Queue.new
    finish = Queue.new
    thread, pid = in_thread(:client) do
      named(name) do
        ready << true
        Timeout.timeout(10) { finish.pop }
      end
    end
    Timeout.timeout(10) { ready.pop }
    yield
  ensure
    stop([thread], [pid], finish) if thread
    # The connection of the run goes back to its pool, unmarked again. Its
    # backend leaves pg_stat_activity a moment after the socket closed.
    ApplicationRecord.connection_handler.flush_idle_connections!
    wait_until_gone(pid) if pid
  end

  # Never raises: an ensure must not replace the failure of the example, and
  # the next client checks first that nothing else holds the gate shut.
  def wait_until_gone(pid, within: 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    ApplicationRecord.uncached do
      loop do
        # Polling the departing backend is separate from the release query.
        next_operation
        db.execute('SELECT pg_stat_clear_snapshot()')
        break unless db.select_value("SELECT 1 FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep 0.05
      end
    end
  end

  before do |example|
    # Earlier examples can leave an unmarked Solid Queue connection in
    # its own pool. Start this deployment with only its own clients.
    handler = ApplicationRecord.connection_handler
    handler.clear_active_connections!
    handler.flush_idle_connections!
    allow(gate).to receive(:installed?).and_return(true) unless example.metadata[:restart]
    allow(Lalabase::Deployment).to receive(:embedding_version).and_return(version) unless example.metadata[:boot]
  end

  it 'keeps the top ten in exact order with a bounded number of database queries' do
    first_activation
    current = live.resolve.reader.generation_id
    stock = Array.new(16) do |degree|
      next_operation
      item = create(:project_capability, project:, description: "item #{degree}")
      store_vector(item, direction(degree * 7), generation_id: current)
      item.id
    end
    counts = []
    tagged do
      reader = search_index(described_class::Authority::Verified.new(organisation_id: org.id))
      30.times do |number|
        angle = number * 3 + 0.25
        answer_with(direction(angle))
        query = ask(from: reader)
        sql = []
        collect = lambda do |*, payload|
          next if payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name])

          sql << payload[:name]
        end
        hits = ActiveSupport::Notifications.subscribed(collect, 'sql.active_record') do
          nearest(query, type: 'ProjectCapability', from: reader)
        end
        expected = stock.sort_by.with_index { |_, index| (index * 7 - angle).abs }.take(10)
        expect(hits.map { |hit| hit.record.id }).to eq(expected)
        counts << sql.size
      end
    end
    expect(counts.max).to be <= 20
  end

  it 'accepts only a declared read-only reporting role and never an old application version' do
    # Substitute only the activity sample. PostgreSQL checks actual privileges
    # of its built-in read-only role. No cluster roles are created by the suite.
    sample = 'reporting'
    role = 'pg_read_all_data'
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with('LALABASE_EMBEDDING_REPORTING_ROLE') { role }
    allow(db).to receive(:select_value).and_wrap_original do |read, query, *args, **options|
      if query.is_a?(String) && query.include?('pg_stat_activity')
        sessions = <<~SQL.squish
          (SELECT datname, backend_type, application_name, usesysid FROM pg_catalog.pg_stat_activity
           UNION ALL SELECT current_database(), 'client backend', #{db.quote(sample)}, 'pg_read_all_data'::regrole::oid) AS sessions
        SQL
        query = query.sub(/(?:pg_catalog\.)?pg_stat_activity/, sessions)
      end
      read.call(query, *args, **options)
    end
    # Older database templates grant CREATE to everyone. Remove that grant
    # only in this test transaction, as on a read-only deployment.
    ApplicationRecord.transaction do
      db.execute('REVOKE CREATE ON SCHEMA public FROM PUBLIC')
      tagged do
        expect(gate.call).to be(true)
        sample = "lalabase:#{'b' * 40}"
        expect(gate.call).to be(false)
        sample = 'reporting'
        db.execute('CREATE SEQUENCE reporting_fixture')
        db.execute('GRANT SELECT ON SEQUENCE reporting_fixture TO PUBLIC')
        expect(gate.call).to be(true)
        db.execute('GRANT USAGE ON SEQUENCE reporting_fixture TO PUBLIC')
        expect(gate.call).to be(false)
        db.execute('REVOKE USAGE ON SEQUENCE reporting_fixture FROM PUBLIC')
        db.execute('GRANT UPDATE ON SEQUENCE reporting_fixture TO PUBLIC')
        expect(gate.call).to be(false)
        db.execute('REVOKE UPDATE ON SEQUENCE reporting_fixture FROM PUBLIC')
        expect(gate.call).to be(true)
        if db.database_version >= 170_000
          db.execute('CREATE MATERIALIZED VIEW reporting_stock AS SELECT 1 AS item')
          db.execute('GRANT MAINTAIN ON reporting_stock TO PUBLIC')
          expect(gate.call).to be(false)
          db.execute('REVOKE MAINTAIN ON reporting_stock FROM PUBLIC')
          expect(gate.call).to be(true)
        end
        role = nil
        expect(gate.call).to be(false)
      end
      raise ActiveRecord::Rollback
    end
  end

  it 'refuses a reporting role that may write a table, one of its columns or the schema' do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with('LALABASE_EMBEDDING_REPORTING_ROLE').and_return('pg_read_all_data')
    allow(db).to receive(:select_value).and_wrap_original do |read, query, *args, **options|
      if query.is_a?(String) && query.include?('pg_stat_activity')
        sessions = <<~SQL.squish
          (SELECT datname, backend_type, application_name, usesysid FROM pg_catalog.pg_stat_activity
           UNION ALL SELECT current_database(), 'client backend', 'reporting', 'pg_read_all_data'::regrole::oid) AS sessions
        SQL
        query = query.sub(/(?:pg_catalog\.)?pg_stat_activity/, sessions)
      end
      read.call(query, *args, **options)
    end
    grants = ['DELETE ON reporting_rows', 'TRUNCATE ON reporting_rows', 'TRIGGER ON reporting_rows', 'INSERT (item) ON reporting_rows',
              'UPDATE (item) ON reporting_rows', 'REFERENCES (item) ON reporting_rows', 'CREATE ON SCHEMA public']
    ApplicationRecord.transaction do
      db.execute('REVOKE CREATE ON SCHEMA public FROM PUBLIC')
      db.execute('CREATE TABLE reporting_rows (item integer)')
      db.execute('GRANT SELECT ON reporting_rows TO PUBLIC')
      tagged do
        expect(gate.call).to be(true)
        grants.each do |grant|
          next_operation
          db.execute("GRANT #{grant} TO PUBLIC")
          expect(gate.call).to be(false), grant
          next_operation
          db.execute("REVOKE #{grant} FROM PUBLIC")
          expect(gate.call).to be(true), grant
        end
      end
      raise ActiveRecord::Rollback
    end
  end

  it 'still blocks a reporting client with the application writer role' do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with('LALABASE_EMBEDDING_REPORTING_ROLE').and_return(db.select_value('SELECT current_user'))
    tagged do
      expect(gate.call).to be(true)
      beside('reporting') { expect(gate.call).to be(false) }
    end
  end

  it 'requires a boot-pinned release and two matching acknowledgements', :boot do
    deployment = Lalabase::Deployment.dup
    deployment.remove_instance_variable(:@embedding_version) if deployment.instance_variable_defined?(:@embedding_version)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with('LALABASE_EMBEDDING_RELEASE').and_return(version)
    allow(ENV).to receive(:[]).with('LALABASE_EMBEDDING_WRITERS').and_return(nil)
    file = instance_double(Pathname, file?: true, read: version)
    unconfirmed = deployment.dup
    allow(unconfirmed).to receive(:revision_file).and_return(file)
    expect(unconfirmed.embedding_version).to be_nil
    allow(deployment).to receive(:revision_file).and_return(file)
    allow(ENV).to receive(:[]).with('LALABASE_EMBEDDING_WRITERS').and_return("session:#{version}")
    expect(deployment.embedding_version).to eq(version)
    allow(file).to receive(:read).and_return('b' * 40)
    expect(deployment.embedding_version).to eq(version)
    next_boot = deployment.dup
    next_boot.remove_instance_variable(:@embedding_version)
    allow(next_boot).to receive(:revision_file).and_return(file)
    expect(next_boot.embedding_version).to be_nil
  end

  it 'pins the reason for a closed deployment to the same boot as the version', :boot do
    allow(ENV).to receive(:[]).and_call_original
    file = instance_double(Pathname, file?: true, read: version)
    boot = lambda do |release, writers = nil|
      allow(ENV).to receive(:[]).with('LALABASE_EMBEDDING_RELEASE').and_return(release)
      allow(ENV).to receive(:[]).with('LALABASE_EMBEDDING_WRITERS').and_return(writers)
      deployment = Lalabase::Deployment.dup
      deployment.remove_instance_variable(:@embedding_version) if deployment.instance_variable_defined?(:@embedding_version)
      allow(deployment).to receive(:revision_file).and_return(file)
      deployment.embedding_version
      deployment
    end
    missing = boot.call(nil)
    expect(boot.call('invalid').embedding_blocker).to eq(:release_invalid)
    expect(boot.call('b' * 40).embedding_blocker).to eq(:revision_mismatch)
    expect(boot.call(version).embedding_blocker).to eq(:writers_unconfirmed)
    valid = boot.call(version, "session:#{version}")
    expect(valid.embedding_blocker).to be_nil
    expect(missing.embedding_blocker).to eq(:release_missing)
    allow(file).to receive(:file?).and_return(false)
    expect(boot.call(version, "session:#{version}").embedding_blocker).to eq(:revision_missing)
    expect(valid.embedding_version).to eq(version)
    expect(valid.embedding_blocker).to be_nil
  end

  %i[de en].each do |locale|
    it "reports the first actual release blocker in #{locale} without input, client details or writes" do
      diagnostic = lambda do |reason|
        next_operation
        output = StringIO.new
        status = described_class::Console.call(action: :readiness, locale:, input: nil, output:)
        expect(status).to eq(reason ? 1 : 0)
        expect(JSON.parse(output.string)).to eq('released' => reason.nil?, 'reason' => reason&.to_s,
                                                'summary' => I18n.t!("embedding_operations.readiness.#{reason || :open}", locale:, fallback: false),
                                                'manual_checks' => %w[session_affinity offline_workers external_writers])
        expect(output.string).not_to include(version, 'private-client')
        expect(gate.call).to eq(reason.nil?)
      end
      before = SystemSetting.count
      tagged do
        diagnostic.call(nil)
        beside('private-client') { diagnostic.call(:clients) }
        beside('pg_dump') { diagnostic.call(nil) }
        allow(gate).to receive(:secured?).and_return(false)
        diagnostic.call(:source_hooks)
        allow(Lalabase::Demo).to receive(:marked?).and_return(true)
        diagnostic.call(:demo)
        allow(gate).to receive(:installed?).and_return(false)
        diagnostic.call(:installation)
      end
      output = StringIO.new
      expect(described_class::Console.call(action: :readiness, locale:, input: nil, output:, extra: true)).to eq(64)
      expect(JSON.parse(output.string).fetch('summary')).not_to include('JSON')
      expect(SystemSetting.count).to eq(before)
      expect(wire.calls).to be_empty
    end
  end

  it 'blocks an unmarked connection, a demo reset, missing writers and a different worker version' do
    expect(gate.call).to be(false)
    tagged do
      expect(gate.call).to be(true)
      allow(Lalabase::Demo).to receive(:enabled?).and_return(true)
      expect(gate.call).to be(false)
      allow(Lalabase::Demo).to receive(:enabled?).and_return(false)
      allow(gate).to receive(:secured?).and_return(false)
      expect(gate.call).to be(false)
      allow(gate).to receive(:secured?).and_call_original
      ready = Queue.new
      finish = Queue.new
      thread, pid = in_thread(:old) do
        tagged('b' * 40) do
          ready << true
          Timeout.timeout(10) { finish.pop }
        end
      end
      Timeout.timeout(10) { ready.pop }
      expect(gate.call).to be(false)
    ensure
      stop([thread], [pid], finish) if thread
    end
  end

  # The nightly backup reads the whole database for minutes. It must not close
  # the gate meanwhile: that pauses a build until somebody resumes it.
  it 'lets a pg_dump read beside the release and still blocks every other client' do
    tagged do
      expect(gate.call).to be(true)
      # One look at the sessions per client: the repetition is the table.
      Prosopite.pause do
        { 'pg_dump' => true, 'pg_dumpall' => false, 'pg_restore' => false, 'psql' => false, '' => false,
          "lalabase:#{'b' * 40}" => false }.each do |name, open|
          expect(gate.call).to be(true), "nothing else connected before #{name.inspect}"
          beside(name) { expect(gate.call).to be(open), "#{name.inspect} beside the release" }
        end
      end
    end
  end

  it 'requires the blob relation hooks even with a uniform deployment' do
    tagged do
      expect(gate.call).to be(true)
      allow(gate).to receive(:protected_relations?).and_call_original
      allow(gate).to receive(:protected_relations?).with(ActiveStorage::Blob, EmbeddingSourceBlob::Writes).and_return(false)
      expect(gate.call).to be(false)
    end
  end

  it 'blocks a previously provisioned demo and recognises an installed index after a restart without configuration', :restart do
    gate.remember!
    rebooted = gate.dup
    rebooted.remove_instance_variable(:@installed) if rebooted.instance_variable_defined?(:@installed)
    tagged do
      expect(rebooted.call).to be(true)
      allow(Lalabase::Demo).to receive(:marked?).and_return(true)
      expect(rebooted.call).to be(false)
    end
    rebooted.remove_instance_variable(:@installed)
    allow(Lalabase::Deployment).to receive(:embedding_version).and_return(nil)
    expect(rebooted.installed?).to be(true)
    expect(rebooted.call).to be(false)
  end

  it 'passes the default release through approval, delivery, activation and the ordinary job' do
    tagged do
      credential.update_columns(embedding_cost_per_1m_cents: 2, included_in_quota: true)
      permit
      create(:project_capability, project:, description: 'original')
      plan = operations.call(action: :plan, **identity, **target)
      expect(plan.fetch(:released)).to be(true)
      approved = operations.call(action: :approve, **identity, offer: plan.fetch(:offer)).fetch(:order)
      expect(SystemSetting.exists?(key: gate::MARKER)).to be(true)
      operations.call(action: :start, **identity, order: approved)
      take(described_class::OperationsJob).each { |entry| ActiveJob::Base.execute(entry) }
      order = live.resolve.order
      ready = operations.call(action: :ready, **identity, order:).fetch(:order)
      operations.call(action: :complete, **identity, order: ready)
      create(:project_capability, project:, description: 'subsequent')
      take(described_class::OperationsJob).each { |entry| ActiveJob::Base.execute(entry) }
      expect(stored(order.target_generation_id, type: 'ProjectCapability').size).to eq(2)
      expect(wire.calls.pluck(3)).to eq(%w[first first])
    end
  end

  it 'settles a reserved answer if a different client version appears during HTTP' do
    tagged do
      first_activation
      create(:project_capability, project:, description: 'one')
      started = transition(:start, customer_order)
      wire.on_request = lambda do |_|
        db.execute("SET application_name = 'old'")
        nil
      end
      described_class::OperationsJob.new.perform(messages_for_job.last)
      expect(gate.call).to be(false)
      expect(live.resolve.order).to have_attributes(state: 'paused', inflight_batch: nil)
      expect(org.ai_usages.pluck(:tokens_used)).to eq([3])
      expect(stored(started.target_generation_id, type: 'ProjectCapability')).to be_empty
      expect(wire.calls.size).to eq(1)
    end
  end

  it 'withdraws rich text changed without callbacks under the same barrier' do
    first = first_activation
    input = note_text('withdrawn', create_embeddings: true)
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [input.id])
    expect(filed(first.target_generation_id)).not_to be_empty
    ActionText::RichText.where(record: input.fragmentable).update_all(body: 'replaced')
    expect(filed(first.target_generation_id)).to be_empty
  end

  it 'checks for a late mixed deployment after the inventory and before handover' do
    tagged do
      permit
      approved = start_build
      ready = transition(:ready, approved)
      allow_any_instance_of(described_class::Completeness).to receive(:verify!).and_wrap_original do |verify, *args, **keys|
        verify.call(*args, **keys).tap { db.execute("SET LOCAL application_name = 'old'") }
      end
      expect_refusal(:closed) { operations.call(action: :complete, **identity, order: ready) }
      expect(live.resolve.activation_id).to be_nil
      expect(live.resolve.order).to eq(ready)
    end
  end

  it 'supports bulk writes with disabled returning and withdraws a replaced file' do
    first = first_activation
    input = note_text('withdrawn', create_embeddings: true)
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [input.id])
    blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('synthetic'), filename: 'example.txt')
    attributes = { record_type: 'Note', record_id: input.fragmentable_id, blob_id: blob.id, name: 'files', created_at: Time.current }
    expect(filed(first.target_generation_id)).not_to be_empty
    result = ActiveStorage::Attachment.insert_all!([attributes], returning: false)
    expect(result.rows).to be_empty
    expect(filed(first.target_generation_id)).to be_empty
  end
end
