# frozen_string_literal: true

# Ruby because it runs inside the app's own runtime: a thin hook with no logic of its own.
#
# Optional, and it changes how the live app talks to its database (Postgres only) while a request that came through the recorder,
# or a job or scheduled task, is under way:
#   - Before a transaction that saved something is committed, one more statement writes the id of the request into the
#     database's own change log. It goes or stays with the transaction.
#   - An insert, update or delete outside a transaction gets one of its own. It succeeds or fails exactly as it would alone,
#     and costs two more trips to the database.
#   - A job takes the id of what queued it along in its payload.
# A database that refuses the marker is found out inside a savepoint; from then on every save goes as if this file were not there.
# So the rows a request changed are known for certain. It lets nobody in.
# Install: save as config/initializers/crumbtrail_tracing.rb, beside crumbtrail_identity.rb.
module CrumbtrailTracing
  JOB = ".j"

  # The names of the jobs that were queued while a request is answered.
  class Queued < ActiveSupport::CurrentAttributes
    attribute :names
  end

  # Around the whole app. The recorder is told how many jobs a request queued, a replay which.
  class Requests
    def initialize(app)
      @app = app
    end

    def call(env)
      return @app.call(env) unless (id = CrumbtrailIdentity::Now.marker)

      Queued.names = []
      answer = defined?(CrumbtrailFilesRan) ? CrumbtrailFilesRan.during(id) { @app.call(env) } : @app.call(env)
      names = Queued.names
      answer[1]["x-crumbtrail-queued"] = CrumbtrailTracing.replayed? ? names.join(",") : names.size.to_s if names.present?
      answer
    end
  end

  class << self
    # What is under way: a request's id, that id and ".j" in a job it queued, or the name of a task that nobody's request started.
    def marker
      CrumbtrailIdentity::Now.marker || @task
    end

    # What a job takes along. One that a job queues keeps the id of the first request.
    def origin
      marker&.delete_suffix(JOB)
    end

    def replayed?
      CrumbtrailIdentity::REPLAYED.match?(origin.to_s)
    end

    # When it began, and which one of those it is. What it was called with is never written, since a password may be in it:
    # " ..." says that there was something.
    def task(name, alone)
      "t#{Time.now.to_i.to_s(16)}-#{Process.pid}.#{name}#{' ...' unless alone}"
    end

    # Runs a job under the id it took along.
    def job(origin, name, alone)
      before = CrumbtrailIdentity::Now.marker
      replay = CrumbtrailIdentity::REPLAYED.match?(origin.to_s)
      origin = nil if replay && !CrumbtrailIdentity.copy?
      # One that is run on the spot, not from a queue, is part of what runs it.
      CrumbtrailIdentity::Now.marker = origin ? "#{origin}#{JOB}" : (marker || task(name, alone))
      origin && replay && defined?(CrumbtrailFilesRan) ? CrumbtrailFilesRan.during(origin) { yield } : yield
    ensure
      CrumbtrailIdentity::Now.marker = before
    end

    def queued(name)
      Queued.names&.push(name)
    end

    # A task of rake that is called by itself, by cron most often. Its threads are its own, so the whole process has the name.
    # Those that only run others, or change the tables, have none.
    def name_task
      called = defined?(::Rake) && ::Rake.respond_to?(:application) ? ::Rake.application.top_level_tasks : []
      name = called.first.to_s[/\A[\w:.-]+/]
      return if name.nil? || name.match?(/\A(db|assets|jobs|resque|sidekiq|solid_queue|good_job|environment|default)\b/)

      @task = task(name, called == [name])
    rescue StandardError
      nil
    end
  end

  # In the app's Postgres connection.
  module Connection
    WRITES = %r{\A(?:\s|/\*.*?\*/|--[^\n]*\n)*(?:insert|update|delete|merge|with\b.*\b(?:insert|update|delete)\b)}im
    MARK = "select pg_logical_emit_message(true, 'crumbtrail:request', %s)::text where %s"

    # Before the commit, and never at the start: the app may set how its transaction is isolated, which must come first.
    def commit_db_transaction(*)
      crumbtrail_mark
      super
    end

    %i[begin_db_transaction begin_isolated_db_transaction exec_restart_db_transaction].each do |begins|
      define_method(begins) do |*with|
        super(*with).tap { execute(crumbtrail_names_rows) if CrumbtrailTracing.replayed? }
      end
    end

    %i[execute exec_query exec_insert exec_insert_all exec_update exec_delete].each do |runs|
      define_method(runs) do |sql, *with, **how, &block|
        save = -> { super(sql, *with, **how, &block) }
        crumbtrail_alone?(sql) ? crumbtrail_marked_alone(&save) : save.call
      end
    end

    private

    # What the driver knows of the connection, also of a transaction that the app began past Rails.
    def crumbtrail_state = (@raw_connection || @connection)&.transaction_status || PG::PQTRANS_IDLE

    # On a private copy only: new rows get the same numbers in every run. It ends with the transaction.
    def crumbtrail_names_rows = "set local crumbtrail.request to #{quote(CrumbtrailTracing.marker)}"

    # One that failed on the way is undone by its commit as ever. An error here is the app's to hear of: its save is not kept.
    def crumbtrail_mark
      return if @crumbtrail_takes == false || !(marker = CrumbtrailTracing.marker) || crumbtrail_state != PG::PQTRANS_INTRANS

      mark = format(MARK, "$1", "txid_current_if_assigned() is not null")
      @crumbtrail_takes = crumbtrail_try(mark, marker) if @crumbtrail_takes.nil?
      exec_query(mark, "Crumbtrail", [marker]) if @crumbtrail_takes
    end

    # Once on each connection, and undone. Whether it is taken is not known where nothing was saved.
    def crumbtrail_try(mark, marker)
      execute("savepoint crumbtrail")
      begin
        exec_query(mark, "Crumbtrail", [marker]).any? || nil
      rescue ActiveRecord::StatementInvalid
        raise unless crumbtrail_state == PG::PQTRANS_INERROR

        false
      ensure
        execute("rollback to savepoint crumbtrail; release savepoint crumbtrail") unless crumbtrail_state == PG::PQTRANS_UNKNOWN
      end
    end

    def crumbtrail_alone?(sql)
      @crumbtrail_takes != false && CrumbtrailTracing.marker && !transaction_open? && WRITES.match?(sql.to_s) && crumbtrail_state == PG::PQTRANS_IDLE
    end

    # Past Rails, so that nothing in the app that waits for a transaction to end hears of it.
    def crumbtrail_marked_alone
      begin
        execute(["begin", (crumbtrail_names_rows if CrumbtrailTracing.replayed?), format(MARK, quote(CrumbtrailTracing.marker), "not pg_is_in_recovery()")].compact.join("; "))
        @crumbtrail_takes = true
      rescue ActiveRecord::StatementInvalid
        raise unless crumbtrail_state == PG::PQTRANS_INERROR

        execute("rollback")
        @crumbtrail_takes = false
        return yield
      end
      saved = false
      yield.tap do
        saved = true
        execute("commit")
      end
    ensure
      execute("rollback") if saved == false && [PG::PQTRANS_INTRANS, PG::PQTRANS_INERROR].include?(crumbtrail_state)
    end
  end

  module Job
    def serialize
      origin = CrumbtrailTracing.origin
      origin ? super.merge("crumbtrail" => origin) : super
    end

    def deserialize(data)
      super
      @crumbtrail = data["crumbtrail"]
      @crumbtrail_alone = data["arguments"].blank?
    end

    def perform_now
      CrumbtrailTracing.job(@crumbtrail, self.class.name, @crumbtrail_alone.nil? ? arguments.empty? : @crumbtrail_alone) { super }
    end
  end

  # Workers written for Sidekiq itself. One that carries a job of Rails is left to Job above.
  class SidekiqClient
    def call(_worker, item, _queue, _pool = nil)
      unless item["wrapped"]
        origin = CrumbtrailTracing.origin
        item["crumbtrail"] ||= origin if origin
        CrumbtrailTracing.queued(item["class"].to_s)
      end
      yield
    end
  end

  class SidekiqServer
    def call(_worker, item, _queue, &job)
      item["wrapped"] ? yield : CrumbtrailTracing.job(item["crumbtrail"], item["class"].to_s, item["args"].blank?, &job)
    end
  end

  # In a replay mail goes to a server beside the copy that delivers none of it, and says which request it was sent for.
  module Mail
    def self.delivering_email(mail)
      return unless CrumbtrailIdentity.copy?

      host, port = ENV["CRUMBTRAIL_MESSAGES"].split(":")
      mail.header["X-Crumbtrail-Request"] = CrumbtrailTracing.marker if CrumbtrailTracing.marker
      mail.delivery_method(:smtp, address: host, port: port.to_i, enable_starttls: false)
    end
  end

  # The recorder's web proxy, or in a replay the one that answers in its place, is told what each outside call is made for: as
  # its user name, which it passes to nobody. For everything that asks Ruby which proxy to use, as Net::HTTP does.
  module Proxy
    def find_proxy(*)
      proxy = super
      marker = CrumbtrailTracing.marker
      return proxy unless proxy && marker && proxy.host == URI(ENV["CRUMBTRAIL_OUTSIDE_PROXY"]).host

      proxy.dup.tap { |told| told.userinfo = "#{URI.encode_www_form_component(marker).gsub('+', '%20')}:x" }
    end
  end
end

ActiveSupport.on_load(:active_record_postgresqladapter) { prepend CrumbtrailTracing::Connection }
ActiveSupport.on_load(:active_job) { prepend CrumbtrailTracing::Job }
ActiveSupport.on_load(:action_mailer) { register_interceptor(CrumbtrailTracing::Mail) } if ENV["CRUMBTRAIL_MESSAGES"].present?
URI::Generic.prepend(CrumbtrailTracing::Proxy) if ENV["CRUMBTRAIL_OUTSIDE_PROXY"].present?

ActiveSupport::Notifications.subscribe(/\Aenqueue(_at|_all)?\.active_job\z/) do |*, told|
  next if told[:exception] || told[:aborted]

  Array(told[:job] || told[:jobs]).each { |job| CrumbtrailTracing.queued(job.class.name) }
end

if defined?(Sidekiq)
  Sidekiq.configure_client { |sidekiq| sidekiq.client_middleware { |all| all.add CrumbtrailTracing::SidekiqClient } }
  Sidekiq.configure_server do |sidekiq|
    sidekiq.client_middleware { |all| all.add CrumbtrailTracing::SidekiqClient }
    sidekiq.server_middleware { |all| all.add CrumbtrailTracing::SidekiqServer }
  end
end

# An image that holds all of an app starts its workers beside the web server, or inside it. On a private copy a check runs the jobs of each
# request itself, right after it: those would take them away at moments of their own, so they wait for as long as the copy is there.
if ENV["CRUMBTRAIL_REPLAY_KEY"].to_s.length >= 32 && ENV["CRUMBTRAIL_HOLD"].to_s.split("\n").include?("*workers")
  Sidekiq.configure_server { |sidekiq| sidekiq.on(:startup) { sleep } } if defined?(Sidekiq)
  SolidQueue.on_start { sleep } if defined?(SolidQueue) && SolidQueue.respond_to?(:on_start)
  Rails.application.config.good_job.execution_mode = :external if defined?(GoodJob) && Rails.application.config.respond_to?(:good_job)
end

Rails.application.config.middleware.insert_after CrumbtrailIdentity::Tells, CrumbtrailTracing::Requests
CrumbtrailTracing.name_task
