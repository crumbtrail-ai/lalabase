# frozen_string_literal: true

require 'rails_helper'

# What:  which vectors leave with an organisation's own access.
# Why:   the vectors of a package were paid for and serve again when the package is chosen
#        again. Deleted by mistake, nothing says so: the search only finds less.
# How:   on rows. Who calls it, and when, is in the specs of the two actors of the access.
RSpec.describe Embeddings::OwnSpaces do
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

    it 'takes vectors of that name that no index claims, and none while no index is about to be built' do
      triple = index.then { |space| tenant { space.delete } && space.triple }
      described_class.delete(organisation)
      expect(vectors).to eq(1)
      described_class.delete(organisation, new_triple: triple)
      expect(vectors).to eq(0)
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
