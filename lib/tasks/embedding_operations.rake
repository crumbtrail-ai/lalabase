# frozen_string_literal: true

namespace :embeddings do
  namespace :operations do
    %i[readiness estimate inspect_access declare confirm revoke ceiling plan approve start pause resume settle ready complete abort status retention prune].each do |action|
      input = %i[readiness estimate].include?(action) ? 'no input' : 'one JSON object on stdin'
      desc "Search generation maintenance, #{action} (#{input}, LOCALE=de|en)"
      task action => :environment do |_, args|
        code = Embeddings::Lifecycle::Console.call(action:, locale: ENV.fetch('LOCALE', I18n.locale.to_s), input: $stdin, output: $stdout, extra: args.extras.any?)
        exit code unless code.zero?
      end
    end
  end
end
