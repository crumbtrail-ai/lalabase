# frozen_string_literal: true

require 'rails_helper'

# What:  the run behind a new own access for finding content.
# Why:   it reads every text of the organisation, so it starts for nobody who switched the
#        AI off meanwhile or took the access away again.
RSpec.describe Embeddings::BackfillOrganisationJob do
  let(:organisation) do
    create(:organisation, ai_enabled: true, embedding_provider: 'openai', embedding_access_token: "sk-new-#{'x' * 24}")
  end

  before { allow(Embeddings::ActivationBackfill).to receive(:call) }

  def spaces = ActsAsTenant.with_tenant(organisation) { EmbeddingSpace.where(organisation_id: organisation.id).to_a }

  it 'makes the index of the access and fills it' do
    described_class.perform_now(organisation)
    expect(spaces.sole).to have_attributes(embedding_provider: 'openai', access_token: organisation.embedding_access_token)
    expect(Embeddings::ActivationBackfill).to have_received(:call).with(organisation, refill: true)
  end

  # Everything that reads asks for the index that serves. Without one nothing is found, how
  # full the index may be.
  it 'hands the index to the reader' do
    described_class.perform_now(organisation)
    expect(organisation.reload.active_embedding_space_id).to eq(spaces.sole.id)
  end

  it 'hands a new key to the index that stays' do
    kept = ActsAsTenant.with_tenant(organisation) { create(:embedding_space, organisation:, access_token: "sk-old-#{'x' * 24}") }
    described_class.perform_now(organisation)
    expect(spaces.sole).to have_attributes(id: kept.id, access_token: organisation.embedding_access_token)
  end

  it 'reads nothing once the AI is switched off' do
    organisation.update!(ai_enabled: false)
    described_class.perform_now(organisation)
    expect(Embeddings::ActivationBackfill).not_to have_received(:call)
    expect(spaces).to be_empty
  end

  it 'reads nothing once the access is gone' do
    organisation.update!(AiSearchAccessAudit::COLUMNS.index_with(nil))
    expect { described_class.perform_now(organisation) }.not_to raise_error
    expect(Embeddings::ActivationBackfill).not_to have_received(:call)
  end

  it 'leaves an index the operator has taken charge of alone' do
    allow(Embeddings::Installation).to receive(:tracked?).with(organisation.id).and_return(true)
    described_class.perform_now(organisation)
    expect(Embeddings::ActivationBackfill).not_to have_received(:call)
  end

  # The second run is about the access that was stored while the first one ran. Dropped, it
  # would leave the new index empty.
  it 'runs one after the other and drops none' do
    expect(described_class).to have_attributes(concurrency_limit: 1, concurrency_on_conflict: :block)
    expect(described_class.new(organisation).concurrency_key).not_to eq(described_class.new(create(:organisation)).concurrency_key)
  end
end
