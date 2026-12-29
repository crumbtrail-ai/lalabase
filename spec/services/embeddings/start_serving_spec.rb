# frozen_string_literal: true

require 'rails_helper'

# What:  the way back to an index an organisation has left before.
# Why:   the pointer alone is not enough: the reader refuses an index that is marked as
#        left, and its vectors may belong to texts that have changed since.
RSpec.describe Embeddings::StartServing, :ci_guard do
  let(:organisation) { create(:organisation, ai_enabled: true, embedding_provider: 'openai', embedding_access_token: "sk-own-#{'x' * 24}") }
  let(:space) { tenant { Embeddings::EnsureSpace.call(organisation:) } }

  def tenant(&) = ActsAsTenant.with_tenant(organisation, &)

  def start = described_class.call(organisation:, space:)

  def symbol_with_vector(text, hash: nil, indexed: false)
    tenant do
      symbol = create(:code_symbol, organisation:, signature: text)
      create(:content_embedding, embeddable: symbol, organisation:, source_hash: hash || ContentEmbedding.source_hash_for(text), **space.triple)
        .tap { |vector| vector.update_columns(indexed:) }
    end
  end

  def readable = tenant { ContentEmbedding.where(organisation_id: organisation.id, indexed: true).ids }

  it 'hands a new index to the reader' do
    start
    expect(organisation.reload.active_embedding_space_id).to eq(space.id)
  end

  it 'takes the mark of an index that was left, and lets only the vectors of unchanged texts answer' do
    space.update_columns(retired_at: 1.day.ago)
    same = symbol_with_vector('def same; end')
    symbol_with_vector('def changed; end', hash: 'f' * 64, indexed: true)

    start
    expect(tenant { space.reload }.retired_at).to be_nil
    expect(readable).to eq([same.id])
    expect(Lalabase::Llm::Factory.embedding_failure(organisation.reload, space: :active)).to be_nil
  end

  # The state the search was stuck in until 28 December 2026.
  it 'mends an index that holds the pointer and is marked as left' do
    space.update_columns(retired_at: 1.day.ago)
    organisation.update!(active_embedding_space_id: space.id)
    start
    expect(tenant { space.reload }.retired_at).to be_nil
    expect(Lalabase::Llm::Factory.embedding_failure(organisation.reload, space: :active)).to be_nil
  end

  it 'leaves the mark of every other index' do
    other = tenant { create(:embedding_space, organisation:, embedding_dims: 768, retired_at: 1.day.ago) }
    space.update_columns(retired_at: 1.day.ago)
    start
    expect(tenant { EmbeddingSpace.where.not(retired_at: nil).ids }).to eq([other.id])
  end

  it 'does not compare the vectors of an index that was never left' do
    symbol_with_vector('def waiting; end')
    start
    expect(readable).to be_empty
  end

  describe '.first' do
    around { |example| with_test_queue_adapter { example.run } }

    def first = described_class.first(organisation:, space:)

    it 'lets an index nobody left answer at once' do
      expect { expect(first).to eq(space) }.not_to have_enqueued_job(Embeddings::BackfillOrganisationJob)
      expect(organisation.reload.active_embedding_space_id).to eq(space.id)
    end

    it 'leaves one that was left to the job that compares it' do
      space.update_columns(retired_at: 1.day.ago)
      expect { expect(first).to be_nil }.to have_enqueued_job(Embeddings::BackfillOrganisationJob).with(organisation)
      expect(organisation.reload.active_embedding_space_id).to be_nil
    end
  end

  {
    'another index answers' => lambda { |organisation|
      other = EmbeddingSpace.create!(organisation:, embedding_provider: 'openai', embedding_model: 'other', embedding_dims: 768)
      organisation.update!(active_embedding_space_id: other.id)
    },
    'the AI was switched off' => ->(organisation) { organisation.update!(ai_enabled: false) },
    'the access moved on' => ->(organisation) { organisation.update!(embedding_dims: 1024) },
    'the access is gone' => ->(organisation) { organisation.update!(AiSearchAccessAudit::COLUMNS.index_with(nil)) }
  }.each do |what, change|
    it "leaves everything as it is where #{what} meanwhile" do
      space.update_columns(retired_at: 1.day.ago)
      # Another request, so the job still holds the organisation as it was.
      tenant { change.call(Organisation.find(organisation.id)) }
      before = organisation.class.where(id: organisation.id).pick(:active_embedding_space_id)

      start
      expect(organisation.class.where(id: organisation.id).pick(:active_embedding_space_id)).to eq(before)
      expect(tenant { space.reload }.retired_at).to be_present
    end
  end
end
