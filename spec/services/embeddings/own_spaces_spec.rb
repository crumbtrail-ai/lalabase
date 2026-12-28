# frozen_string_literal: true

require 'rails_helper'

# What:  which vectors leave with an organisation's own access.
# Why:   the vectors of a package were paid for and serve again when the package is chosen
#        again. Deleted by mistake, nothing says so: the search only finds less.
# How:   on rows. Who calls it, and when, is in the specs of the two actors of the access.
RSpec.describe Embeddings::OwnSpaces, :ci_guard do
  let(:organisation) { create(:organisation) }
  let(:credential) { create(:ai_credential) }

  def tenant(&) = ActsAsTenant.with_tenant(organisation, &)

  def index(**columns)
    tenant do
      create(:embedding_space, organisation:, **columns).tap do |space|
        create(:content_embedding, embeddable: create(:code_symbol, organisation:), organisation:, **space.triple)
      end
    end
  end

  def vectors = tenant { ContentEmbedding.count }

  describe '.delete' do
    it 'leaves the vectors of a package, also when the new index would carry their name' do
      package = index(ai_credential_id: credential.id)
      described_class.delete(organisation, new_triple: package.triple)
      expect(tenant { EmbeddingSpace.exists?(package.id) }).to be(true)
      expect(vectors).to eq(1)
    end

    it 'takes an index an own key filled together with its vectors' do
      own = index
      described_class.delete(organisation)
      expect(tenant { EmbeddingSpace.exists?(own.id) }).to be(false)
      expect(vectors).to eq(0)
    end

    it 'takes vectors of that name that no index claims, and none while no index is about to be built' do
      triple = index.then { |space| tenant { space.delete } && space.triple }
      described_class.delete(organisation)
      expect(vectors).to eq(1)
      described_class.delete(organisation, new_triple: triple)
      expect(vectors).to eq(0)
    end
  end

  describe 'with an access of the platform' do
    before do
      organisation.update!(embedding_credential: credential, embedding_provider: 'openai', embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    end

    it 'names the index of that access and no other' do
      expect(described_class.platform(organisation)).to be_nil
      tenant { create(:embedding_space, organisation:, ai_credential_id: credential.id, embedding_dims: 768) }
      expect(described_class.platform(organisation)).to be_nil
      space = index(ai_credential_id: credential.id)
      expect(described_class.platform(organisation)).to eq(space)
      organisation.embedding_credential = nil
      expect(described_class.platform(organisation)).to be_nil
    end

    # The name is taken, not the account: what a package filled under another one was paid for.
    it 'leaves what another account filled under another name' do
      index(ai_credential_id: create(:ai_credential).id, embedding_model: 'text-embedding-3-large')
      described_class.delete(organisation, new_triple: { embedding_provider: 'openai', embedding_model: 'text-embedding-3-small', embedding_dims: 1536 },
                                           credential_id: credential.id)
      expect(vectors).to eq(1)
    end

    # Many organisations search over one account of the platform, each in an index of its own.
    it 'never reaches the index of another organisation that searches over the same account' do
      other = create(:organisation)
      foreign = ActsAsTenant.with_tenant(other) do
        create(:embedding_space, organisation: other, ai_credential_id: credential.id).tap do |space|
          create(:content_embedding, embeddable: create(:code_symbol, organisation: other), organisation: other, **space.triple)
        end
      end

      expect(described_class.platform(organisation)).to be_nil
      described_class.delete(organisation, new_triple: foreign.triple, credential_id: create(:ai_credential).id)
      ActsAsTenant.with_tenant(other) do
        expect(EmbeddingSpace.exists?(foreign.id)).to be(true)
        expect(ContentEmbedding.count).to eq(1)
      end
    end

    it 'keeps its own index under the new name and gives up that of another account' do
      own = index(ai_credential_id: credential.id)
      described_class.delete(organisation, new_triple: own.triple, credential_id: credential.id)
      expect(vectors).to eq(1)
      described_class.delete(organisation, new_triple: own.triple, credential_id: create(:ai_credential).id)
      expect(vectors).to eq(0)
      expect(tenant { EmbeddingSpace.exists?(own.id) }).to be(false)
    end
  end

  it 'names no index where none answers' do
    expect(described_class.active(organisation)).to be_nil
    expect(described_class).not_to be_serving(organisation)
  end

  { 'its own' => true, "a package's" => false }.each do |whose, own|
    it "tells that the index that answers is #{whose}" do
      space = tenant { create(:embedding_space, organisation:, ai_credential_id: (credential.id unless own)) }
      organisation.update!(active_embedding_space_id: space.id)
      expect(described_class.active(organisation)).to eq(space)
      expect(described_class.serving?(organisation)).to be(own)
    end
  end
end
