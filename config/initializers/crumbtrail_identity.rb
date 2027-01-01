# frozen_string_literal: true

# Ruby because it runs inside the app's own runtime: a thin hook with no logic of its own.
#
# Says to Crumbtrail's recorder who was signed in on each request, and on a private copy lets a recorded request run again as
# that person. On a live app it adds one header to an answer, and nothing else. Install: save as
# config/initializers/crumbtrail_identity.rb.
# Knows Devise (its default scope), the sign-in that Rails 8 generates, and session[:user_id]. An app that signs people in
# another way says how in config/initializers/crumbtrail_sign_in.rb, which is read after this file:
#     CrumbtrailIdentity.who = ->(env) { the id of the signed-in user, or nil }
#     CrumbtrailIdentity.run_as = ->(env, id) { signs that user in for this one request, and returns nil if there is none }
#
# Requests that are signed with a key of the app's own (an API key, a token) are nobody's sign-in, and no recording holds the key. Two
# lines go where the app finds the key, here for the model ApiKey:
#     key = CrumbtrailIdentity.key_given { |id| ApiKey.find_by(id: id) } || find_by(sent)   # first; nil unless on a private copy
#     CrumbtrailIdentity.key_used(key.id)                                                   # last, once the app takes it
# What is said is the number of the key's row and never the key: one that is written like a key is not said at all.
#
# For whoever checks this file: running as someone else needs all of these, see copy? and RunsAs.
#   1. The app's environment holds CRUMBTRAIL_REPLAY_KEY, 32 characters or more, and the request sends the same key.
#   2. The app's database holds the mark that Crumbtrail writes into a private copy when it makes one: a digest of that key in
#      crumbtrail_scan.copy_mark. Crumbtrail never writes to a live database, so a key set there by mistake opens nothing.
#   3. The request carries the id of a replay.
# Never set the key where real people use the app all the same: the log says so at each start.
module CrumbtrailIdentity
  RECORDED = /\A[0-9a-f]{1,16}\.[0-9]{1,20}\z/
  REPLAYED = /\As\.[0-9]{1,18}\z/
  LENT = "crumbtrail.lent" # whom the session named before a replay's user was put there

  # What is under way in this thread. Rails empties it before and after every request and job.
  class Now < ActiveSupport::CurrentAttributes
    attribute :marker, :user, :key, :as_key
  end

  class << self
    attr_accessor :who, :run_as

    # The last id counts: the recorder adds its own after any that a caller sent. Whatever has another form is no id.
    def id_of(env)
      id = env["HTTP_X_CRUMBTRAIL_REQUEST"].to_s.split(",").last.to_s.strip
      id if RECORDED.match?(id) || (REPLAYED.match?(id) && copy?)
    rescue StandardError
      nil
    end

    def key
      key = ENV["CRUMBTRAIL_REPLAY_KEY"].to_s
      key if key.bytesize >= 32
    end

    # Whether this app runs on a private copy: it has a key, and its database the mark of that key. Without a key the database
    # is not asked. Only a yes is remembered.
    def copy?
      return false unless key

      @copy ||= ActiveRecord::Base.connection_pool.with_connection do |db|
        db.adapter_name.start_with?("Post") &&
          # A statement that fails would end a transaction that is open.
          db.select_value("select to_regclass('crumbtrail_scan.copy_mark') is not null") &&
          db.exec_query("select 1 from crumbtrail_scan.copy_mark where key_digest = $1", "Crumbtrail", [Digest::SHA256.hexdigest(key)]).any?
      end
    rescue StandardError
      false
    end

    def key_used(id)
      Now.key = id.to_s if /\A[0-9A-Za-z-]{1,36}\z/.match?(id.to_s)
    end

    def key_given
      yield Now.as_key if Now.as_key
    rescue StandardError
      nil # not a key of this app: the request is refused as any other
    end

    def signed_in(env)
      return who.call(env) if who
      return Now.user if Now.user
      return ::Current.session&.user_id if generated_sign_in?

      session = env["rack.session"]
      session["user_id"] if session.respond_to?(:loaded?) && session.loaded?
    end

    def sign_in(env, id)
      return run_as.call(env, id) if run_as

      warden = env["warden"]
      # Asked first: it loads the routes, which say what kinds of users there are.
      kinds = warden && defined?(::Devise) ? ::Devise.mappings : {}
      scope = kinds.empty? ? warden&.config&.default_scope : ::Devise.default_scope
      model = kinds.empty? ? ::User : kinds.fetch(scope).to
      return unless (user = model.find_by(model.primary_key => id))

      if warden # no callbacks: nothing is counted or noted as a sign-in
        warden.set_user(user, scope: scope, store: false, run_callbacks: false)
        Now.user = user.id
      elsif generated_sign_in?
        ::Current.session = ::Session.new(user: user)
      else
        env[LENT] = env["rack.session"]["user_id"]
        env["rack.session"]["user_id"] = user.id
      end
      user
    end

    # The session goes back to the caller with the answer, signed as the live app signs its own: it must not say that somebody is
    # signed in who never did. Whoever the app itself signed in meanwhile stays.
    def take_back(env, id)
      return unless env.key?(LENT) && (session = env["rack.session"])

      had, now = env.delete(LENT), session["user_id"]
      Now.user = now
      return unless now.to_s == id.to_s

      had.nil? ? session.delete("user_id") : session["user_id"] = had
    end

    private

    # What "bin/rails generate authentication" makes.
    def generated_sign_in?
      defined?(::Current) && defined?(::Session) && ::Current.respond_to?(:session=) && ::Session.respond_to?(:column_names) && ::Session.column_names.include?("user_id")
    end
  end

  # Around the whole app, so that an answer to a request that failed is told of too.
  class Tells
    def initialize(app)
      @app = app
    end

    def call(env)
      return @app.call(env) unless (id = CrumbtrailIdentity.id_of(env))

      Now.marker = id
      @app.call(env).tap { |answer| tell(env, answer[1]) }
    end

    private

    # The recorder takes it off again before the caller gets the answer.
    def tell(env, headers)
      user = CrumbtrailIdentity.signed_in(env).to_s
      user = [user, Now.key && "##{Now.key}"].select(&:present?).join(" ")
      headers["x-crumbtrail-user"] = user if user.match?(/\A[[:graph:]]+( #[[:graph:]]+)?\z/) && user.length <= 128
    rescue StandardError
      nil
    end
  end

  # Last before the app's own code, where the session is known.
  class RunsAs
    def initialize(app)
      @app = app
    end

    def call(env)
      sign_in(env) if env["HTTP_X_CRUMBTRAIL_RUN_AS"] && REPLAYED.match?(Now.marker.to_s) && CrumbtrailIdentity.copy?
      @app.call(env)
    ensure
      CrumbtrailIdentity.take_back(env, env["HTTP_X_CRUMBTRAIL_RUN_AS"]) if env.key?(LENT)
    end

    private

    def sign_in(env)
      return unless ActiveSupport::SecurityUtils.secure_compare(env["HTTP_X_CRUMBTRAIL_REPLAY_KEY"].to_s, CrumbtrailIdentity.key)

      user, key = env["HTTP_X_CRUMBTRAIL_RUN_AS"].split("#", 2)
      return CrumbtrailIdentity.sign_in(env, user) unless key

      # The app's own function that finds the key asks for it, once it sees that one was sent.
      Now.as_key = key
      env["HTTP_AUTHORIZATION"] ||= "Bearer of-a-replay"
    rescue StandardError
      nil
    end
  end

  # In a replay, a sign-in among it, the recorded form token belongs to a session that is not here. The id of a replay is taken
  # on a private copy only.
  module NoFormToken
    private

    def verified_request?
      REPLAYED.match?(Now.marker.to_s) || super
    end
  end
end

Rails.application.config.middleware.insert_after ActionDispatch::Executor, CrumbtrailIdentity::Tells
Rails.application.config.middleware.use CrumbtrailIdentity::RunsAs

if defined?(Warden::Manager)
  # Only what the app itself asked for: nobody is looked up for this.
  Warden::Manager.after_set_user { |user, auth, how| CrumbtrailIdentity::Now.user = user.id if how[:scope] == auth.config.default_scope }
  Warden::Manager.before_logout { |_, auth, how| CrumbtrailIdentity::Now.user = nil if how[:scope] == auth.config.default_scope }
end

if ENV["CRUMBTRAIL_REPLAY_KEY"].present?
  ActiveSupport.on_load(:action_controller_base) { prepend CrumbtrailIdentity::NoFormToken }
  Rails.application.config.after_initialize do
    Rails.logger&.fatal("CRUMBTRAIL_REPLAY_KEY is set for this app. That belongs only on a private copy made by Crumbtrail. If real people use this app, remove it now.")
  end
end
