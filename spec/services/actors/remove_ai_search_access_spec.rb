# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Actors::RemoveAiSearchAccess, :ci_guard do
  let(:key) { "sk-own-#{'x' * 24}" }
  let(:organisation) do
    create(:organisation, ai_enabled: true, embedding_provider: 'openai_compatible', embedding_access_token: key,
                          embedding_api_base: 'https://ki.example.com/v1', embedding_organization_id: 'org-1', embedding_model: 'bge-m3', embedding_dims: 1024)
  end
  let(:user) { create(:user) }

  def remove(actor: user) = described_class.call(organisation:, current_user: actor)

  def tenant(&) = ActsAsTenant.with_tenant(organisation, &)

  def index(credential: nil, **triple)
    tenant do
      space = create(:embedding_space, organisation:, ai_credential_id: credential&.id, **triple)
      create(:content_embedding, embeddable: create(:code_symbol, organisation:), organisation:,
                                 embedding: Array.new(space.embedding_dims, 0.1), **space.triple)
      space
    end
  end

  def own_index
    index(embedding_provider: 'openai_compatible', embedding_model: 'bge-m3', embedding_dims: 1024)
      .tap { |space| organisation.update!(active_embedding_space_id: space.id) }
  end

  def providers_of_vectors = tenant { ContentEmbedding.where(organisation_id: organisation.id).pluck(:embedding_provider) }

  def audit = tenant { Activity.where(action: AiProtocolActions::SEARCH_ACCESS_CHANGED).to_a }

  it 'clears every column of the access, its index and the copy of its key' do
    own = own_index
    expect(remove).to be_success

    row = organisation.reload
    # Written out: a column that left the list of the audit would stay behind unseen.
    expect(row).to have_attributes(embedding_provider: nil, embedding_access_token: nil, embedding_api_base: nil,
                                   embedding_organization_id: nil, embedding_model: nil, embedding_dims: nil)
    expect(row.active_embedding_space_id).to be_nil
    expect(providers_of_vectors).to be_empty
    expect(tenant { EmbeddingSpace.exists?(own.id) }).to be(false)
    expect(audit.sole).to have_attributes(actor_id: user.id)
    expect(audit.sole.parameters).to include('from_provider' => 'openai_compatible', 'to_provider' => nil, 'own_token_present' => false)
    expect(audit.sole.parameters.to_json).not_to include(key)
  end

  # The protocol names what was taken away, not what this tab had read before.
  it 'reports the access another admin stored meanwhile' do
    organisation
    Organisation.find(organisation.id).update!(embedding_model: 'e5')
    expect(remove).to be_success
    expect(audit.sole.parameters).to include('from_model' => 'e5', 'to_model' => nil)
  end

  it 'leaves the index of a package alone' do
    package = index(credential: create(:ai_credential), embedding_provider: 'vertex_ai', embedding_model: 'text-multilingual-embedding-002', embedding_dims: 768)
    organisation.update!(active_embedding_space_id: package.id)
    expect(remove).to be_success
    expect(providers_of_vectors).to eq(['vertex_ai'])
    expect(organisation.reload.active_embedding_space_id).to eq(package.id)
  end

  # The same promise as for an own key: the choice goes, and what was computed for it.
  describe 'an access of the platform' do
    let(:credential) { create(:ai_credential, region: 'eu', display_name: 'Example Search') }
    let(:key) { nil }
    let(:organisation) { create(:organisation, ai_enabled: true, embedding_credential: credential, **triple) }
    let(:triple) { { embedding_provider: 'openai', embedding_model: 'text-embedding-3-small', embedding_dims: 1536 } }
    let!(:platform) { index(credential:, **triple).tap { |space| organisation.update!(active_embedding_space_id: space.id) } }

    it 'goes with its index and leaves the credential of the operator alone' do
      other = index(credential: create(:ai_credential), embedding_provider: 'vertex_ai', embedding_model: 'text-multilingual-embedding-002', embedding_dims: 768)
      expect(remove).to be_success
      expect(organisation.reload).to have_attributes(embedding_credential_id: nil, embedding_provider: nil, active_embedding_space_id: nil)
      expect(tenant { EmbeddingSpace.ids }).to eq([other.id])
      expect(providers_of_vectors).to eq(['vertex_ai'])
      expect(credential.reload).to be_enabled
      expect(audit.sole.parameters).to include('from_platform' => true, 'from_recipient' => 'OpenAI (GPT) – Example Search', 'to_platform' => false)
    end

    # The package reads the very same index.
    it 'leaves its index to a package beside it' do
      organisation.update!(ai_package: create(:ai_package, :offering_search, embedding_credential: credential), ai_package_tier_key: 'fast')
      expect(remove).to be_success
      expect(organisation.reload).to have_attributes(embedding_credential_id: nil, active_embedding_space_id: platform.id)
      expect(providers_of_vectors).to eq(['openai'])
    end

    # Such a row stands for the own access and reads no index itself.
    it 'takes its index along beside a package row that only stands for the own access' do
      organisation.update!(ai_package: create(:ai_package, kind: 'custom'))
      expect(remove).to be_success
      expect(organisation.reload.active_embedding_space_id).to be_nil
      expect(providers_of_vectors).to be_empty
    end

    it 'leaves the pointer to another index alone' do
      answering = index(credential: create(:ai_credential), embedding_provider: 'vertex_ai', embedding_model: 'text-multilingual-embedding-002', embedding_dims: 768)
      organisation.update!(active_embedding_space_id: answering.id)
      expect(remove).to be_success
      expect(organisation.reload.active_embedding_space_id).to eq(answering.id)
      expect(providers_of_vectors).to eq(['vertex_ai'])
    end

    it 'leaves the generations of an operator in place' do
      allow(Embeddings::Installation).to receive(:tracked?).and_return(true)
      expect(remove).to be_success
      expect(organisation.reload).to have_attributes(embedding_credential_id: nil, active_embedding_space_id: platform.id)
      expect(providers_of_vectors).to eq(['openai'])
    end
  end

  it 'works with a key that cannot be read any more, nor its copy at the index' do
    own = own_index
    tenant { EmbeddingSpace.where(id: own.id).update_all("access_token = 'no ciphertext'") }
    Organisation.where(id: organisation.id).update_all("embedding_access_token = 'no ciphertext'")
    organisation.reload
    expect(remove).to be_success
    expect(organisation.reload).not_to be_ai_own_search_stored
    expect(tenant { EmbeddingSpace.exists?(own.id) }).to be(false)
  end

  it 'removes nothing without its entry in the protocol' do
    own_index
    expect(remove(actor: nil)).not_to be_success
    expect(organisation.reload.embedding_access_token).to eq(key)
    expect(providers_of_vectors).to eq(['openai_compatible'])
  end

  it 'leaves the generations of an operator in place' do
    own = own_index
    allow(Embeddings::Installation).to receive(:tracked?).and_return(true)
    expect(remove).to be_success
    expect(organisation.reload).to have_attributes(embedding_access_token: nil, active_embedding_space_id: own.id)
    expect(providers_of_vectors).to eq(['openai_compatible'])
  end
end
