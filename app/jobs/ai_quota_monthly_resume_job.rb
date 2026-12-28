# frozen_string_literal: true

# Monthly quota-reset catch-up (decision 5A/D13, config/recurring.yml). After the
# calendar month rolls over, every org's budget is fresh again — so re-drive the
# embeddings that were paused while the quota was exhausted, OLDEST backlog first
# (fairness when many orgs reset at once).
#
# Each org's resume is a separate AiQuotaResumeJob whose backfill is quota-aware:
# an org whose fresh budget is still too small for its backlog embeds what it can
# and leaves the rest pending (no endless loop, plan §13 / test 18).
#
# The index of an access of the platform an organisation chose for its search alone
# (Organisation#ai_platform_search?) is filled by one run over everything, and no record
# waits for that. So the backlog does not know a run the quota stopped. Those
# organisations are asked as well, after the backlog: the resume looks for the gaps.
class AiQuotaMonthlyResumeJob < ApplicationJob
  queue_as :default

  def perform
    ids = Embeddings::PendingBacklog.organisation_ids_oldest_first |
          Organisation.where.not(embedding_credential_id: nil).order(:created_at).ids
    # ONE load, then iterate in the oldest-first order (no per-id N+1).
    organisations = Organisation.where(id: ids)
    organisations = organisations.where.not(id: Embeddings::Installation.managed_ids) if Embeddings::Installation.installed?
    organisations_by_id = organisations.index_by(&:id)
    ids.each do |organisation_id|
      organisation = organisations_by_id[organisation_id]
      next unless organisation&.ai_enabled?

      AiQuotaResumeJob.perform_later(organisation)
    end
  end
end
