# frozen_string_literal: true

require 'rails_helper'

# What:  the one word the page of the AI access says about "Inhalte finden".
# Why:   "ready" over an empty index would tell an admin that the AI can look things up
#        while it finds nothing, and "working" for ever hides a run that died.
RSpec.describe Embeddings::AccessState do
  include ActiveSupport::Testing::TimeHelpers

  let(:organisation) { create(:organisation, ai_enabled: true) }

  def set_up(**)
    organisation.update!(embedding_provider: 'openai', embedding_access_token: "sk-own-#{'x' * 24}", **)
  end

  def tenant(&) = ActsAsTenant.with_tenant(organisation, &)

  # The index the own access reads and writes.
  def index(**)
    tenant { create(:embedding_space, organisation:, access_token: organisation.embedding_access_token, **) }
      .tap { |space| organisation.update_columns(active_embedding_space_id: space.id) }
  end

  def text(found: false)
    tenant do
      symbol = create(:code_symbol, organisation:)
      create(:content_embedding, embeddable: symbol, organisation:) if found
    end
  end

  def note(**)
    tenant { create(:note, organisation:, project: create(:project, organisation:), create_embeddings: true, **) }
  end

  def result(**) = described_class.call(organisation: organisation.reload, **)

  it 'is missing without an access, and names nobody' do
    expect(result).to have_attributes(state: :missing, recipient: nil, own: false, missing?: true, attention?: true)
  end

  it 'names the recipient of an own access and that it is an own one' do
    set_up
    index
    expect(result).to have_attributes(state: :ready, recipient: 'OpenAI (GPT)', own: true, missing?: false, attention?: false, incomplete?: false)
  end

  it 'tells an access of the platform from an own key, and lets a package speak for itself' do
    credential = create(:ai_credential, region: 'eu', display_name: 'Example Search')
    organisation.update!(embedding_credential: credential, embedding_provider: 'openai', embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    organisation.update_columns(active_embedding_space_id: tenant { Embeddings::EnsureSpace.call(organisation:) }.id)
    expect(result).to have_attributes(state: :ready, recipient: 'OpenAI (GPT) – Example Search', own: true, platform: true)

    organisation.update!(ai_package: create(:ai_package, :offering_search, embedding_credential: credential), ai_package_tier_key: 'fast')
    expect(result).to have_attributes(state: :ready, own: false, platform: false)
  end

  it 'is broken with a key that cannot be read' do
    set_up
    Organisation.where(id: organisation.id).update_all("embedding_access_token = 'no ciphertext'")
    expect(result).to have_attributes(state: :broken, missing?: false, attention?: true)
  end

  # After a package was chosen its access gets the texts, and the own one answers until the
  # new index is complete.
  describe 'with one access that writes and another that answers' do
    let(:package) { create(:ai_package, :with_tiers, active: true) }

    before do
      set_up
      organisation.update!(active_embedding_space_id: tenant { Embeddings::EnsureSpace.call(organisation:) }.id)
      choice = Actors::SelectAiPackage.selection_params(organisation, package:, tier_key: 'fast')
      Actors::SelectAiPackage.call(organisation:, current_user: create(:user), params: { ai_package_id: package.id, **choice })
    end

    # Two questions to the factory about one organisation, asked here on purpose.
    def failures
      Prosopite.pause do
        %i[configured active].index_with { |space| Lalabase::Llm::Factory.embedding_failure(organisation.reload, space:) }
      end
    end

    it 'is not broken while both can be used' do
      expect(failures.values).to all(be_nil)
      expect(result.state).not_to eq(:broken)
    end

    it 'is broken as soon as the one that writes cannot be used' do
      package.embedding_credential.update_columns(enabled: false)
      expect(failures[:configured]).to be_present
      expect(result.state).to eq(:broken)
    end

    it 'is broken as soon as the one that answers cannot be used' do
      tenant { EmbeddingSpace.where(ai_credential_id: nil).update_all("access_token = 'no ciphertext'") }
      Organisation.where(id: organisation.id).update_all("embedding_access_token = 'no ciphertext'")
      expect(failures).to match(configured: nil, active: be_present)
      expect(result.state).to eq(:broken)
    end
  end

  it 'waits while the AI is switched off' do
    set_up
    organisation.update!(ai_enabled: false)
    expect(result).to have_attributes(state: :waiting, attention?: false)
  end

  it 'is paused while the quota is used up, whatever still waits' do
    set_up
    index
    note(embeddings_creation_flag: nil)
    expect(result.state).to eq(:working)
    allow(EmbeddingReprocessingService).to receive(:pause_reason).and_return(:quota_exceeded)
    expect(result).to have_attributes(state: :paused, attention?: false, incomplete?: true)
  end

  it 'leaves the words to the review of the operator' do
    set_up
    expect(result(overview: instance_double(Embeddings::Lifecycle::Review::Overview)).state).to eq(:reviewed)
  end

  it 'is ready once every text is in the index' do
    set_up
    index
    text(found: true)
    expect(result.state).to eq(:ready)
  end

  it 'works while records wait, also beside a failed one' do
    set_up
    index
    note(embeddings_creation_flag: nil)
    note(embedding_creation_error: 'boom')
    expect(result.state).to eq(:working)
  end

  it 'says that some texts failed once nothing is left to do' do
    set_up
    index
    note(embeddings_creation_flag: true, embedding_creation_error: 'boom')
    expect(result).to have_attributes(state: :partial, attention?: false, incomplete?: true)
  end

  # The records count as done: their vectors belonged to the access before.
  it 'works while a new index is filled although no record waits' do
    set_up
    index
    text
    expect(result.state).to eq(:working)
  end

  it 'works before the run has made the index' do
    set_up
    text
    expect(result.state).to eq(:working)
  end

  it 'says that texts are missing once no run can be left' do
    set_up
    index(updated_at: 13.hours.ago)
    text
    expect(result.state).to eq(:partial)
  end

  # The lock of a run ends with LONGEST_RUN, so from that moment on none can be left.
  it 'gives a run exactly the time it may take' do
    set_up
    space = index
    text
    longest = Embeddings::ReindexOrganisationJob::LONGEST_RUN
    states = freeze_time do
      [longest - 1.second, longest, longest + 1.second].map do |age|
        space.update_columns(updated_at: age.ago)
        Prosopite.pause { result.state }
      end
    end
    expect(states).to eq(%i[working partial partial])
  end

  # The run that fills it stops at the quota and is taken up next month. No record waits for
  # it, so nothing but the gap says that something is left.
  describe 'the index of an access of the platform' do
    let(:credential) { create(:ai_credential, region: 'eu') }

    before do
      organisation.update!(embedding_credential: credential, embedding_provider: 'openai', embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
      index(access_token: nil, ai_credential_id: credential.id, updated_at: 13.hours.ago)
    end

    def use_up_the_quota = organisation.update!(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)

    it 'is paused while texts are missing and the quota is used up' do
      text
      expect(result.state).to eq(:partial)
      use_up_the_quota
      expect(result.state).to eq(:paused)
    end

    it 'is ready with a used up quota where no text is missing' do
      use_up_the_quota
      expect(result.state).to eq(:ready)
    end

    it 'is not paused by a quota this access takes nothing from' do
      credential.update!(included_in_quota: false)
      text
      use_up_the_quota
      expect(result.state).to eq(:partial)
    end
  end

  # Its rows wait for a job each, so the count of what waits is the whole truth.
  it 'does not judge the index of a package by it' do
    package = create(:ai_package, :with_tiers, active: true, embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
    index(ai_credential_id: package.embedding_credential_id, updated_at: 13.hours.ago)
    text
    expect(result).to have_attributes(own: false, state: :ready)
  end
end
