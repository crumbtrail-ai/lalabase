# frozen_string_literal: true

require 'rails_helper'

# What:  storing the own access for finding content, and what happens to the index that
#        exists: whose vectors go, which stay, and which run fills the new one.
# Why:   the texts of the whole organisation go to the new recipient from here on. Vectors
#        of an access that is gone must not stay behind, those of a package must.
# How:   the access is built as Lalabase::Llm::SearchAccessCheck hands it over; the check
#        has its own spec.
RSpec.describe Actors::SaveAiSearchAccess, :ci_guard do
  let(:organisation) { create(:organisation, ai_enabled: true) }
  let(:user) { create(:user) }
  let(:key) { "sk-new-#{'x' * 24}" }
  let(:openai) { values('openai', embedding_access_token: key) }

  around { |example| with_test_queue_adapter { example.run } }

  def values(provider, **columns)
    { embedding_provider: provider, embedding_api_base: nil, embedding_organization_id: nil, embedding_model: nil, embedding_dims: nil, **columns }
  end

  def access(values)
    Lalabase::Llm::SearchAccessCheck::Access.new(columns: values, stored: Lalabase::Llm::SearchAccessCheck.stored(organisation))
  end

  def save(values = openai, actor: user, judged: access(values))
    described_class.call(organisation:, access: judged, current_user: actor)
  end

  def tenant(&) = ActsAsTenant.with_tenant(organisation, &)

  def audit
    tenant { Activity.where(action: AiProtocolActions::SEARCH_ACCESS_CHANGED).to_a }
  end

  # An index with one vector in it.
  def index(**columns)
    tenant do
      space = create(:embedding_space, organisation:, **columns)
      dims = space.embedding_dims
      create(:content_embedding, embeddable: create(:code_symbol, organisation:), organisation:, embedding: Array.new(dims, 0.1),
                                 **space.triple)
      space
    end
  end

  def vectors = tenant { ContentEmbedding.where(organisation_id: organisation.id).pluck(:embedding_provider, :embedding_model, :embedding_dims) }

  def set_up(**columns)
    organisation.update!(values('openai', embedding_access_token: "sk-old-#{'x' * 24}", **columns))
  end

  it 'stores the access, writes the protocol and starts the run that reads the texts' do
    expect { expect(save).to be_success }.to have_enqueued_job(Embeddings::BackfillOrganisationJob).with(organisation).once

    expect(organisation.reload).to have_attributes(embedding_provider: 'openai', embedding_access_token: key)
    expect(audit.sole).to have_attributes(actor_id: user.id, trackable_id: organisation.id)
    expect(audit.sole.parameters).to include('from_provider' => nil, 'to_provider' => 'openai', 'own_token_present' => true, 'token_rotated' => true)
    expect(audit.sole.parameters.to_json).not_to include(key)
  end

  it 'tells nobody by notification' do
    expect { save }.not_to(change { OutboxEvent.unscoped.count })
  end

  it 'reads nothing while the AI is switched off' do
    organisation.update!(ai_enabled: false)
    expect { expect(save).to be_success }.not_to have_enqueued_job
    expect(organisation.reload).to be_ai_own_search_stored
  end

  it 'stores nothing without its entry in the protocol' do
    expect { expect(save(actor: nil)).not_to be_success }.not_to have_enqueued_job
    expect(organisation.reload).not_to be_ai_own_search_stored
  end

  it 'refuses beside a package, which brings an access of its own' do
    organisation.update!(ai_package: create(:ai_package, :with_tiers, active: true))
    expect(save).to have_attributes(success?: false, code: :package_governs)
    expect(organisation.reload).not_to be_ai_own_search_stored
  end

  # Such a row stands for the own access and routes nothing itself (Lalabase::Llm::Factory).
  it 'stores the access beside a package row that only stands for the own access' do
    organisation.update!(ai_package: create(:ai_package, kind: 'custom'))
    expect(save).to be_success
    expect(organisation.reload).to be_ai_own_search_in_use
  end

  it 'refuses an answer that was given about another state of the access' do
    judged = access(openai)
    set_up
    expect(save(judged:)).not_to be_success
    expect(organisation.reload.embedding_access_token).to start_with('sk-old')
    expect(audit).to be_empty
  end

  describe 'the index of the access before' do
    it 'goes with its vectors when the recipient changes' do
      set_up
      left = index
      organisation.update!(active_embedding_space_id: left.id)

      expect(save(values('openai_compatible', embedding_access_token: key, embedding_api_base: 'https://ki.example.com/v1',
                                              embedding_model: 'bge-m3', embedding_dims: 1024))).to be_success
      expect(organisation.reload.active_embedding_space_id).to be_nil
      expect(vectors).to be_empty
      expect(tenant { EmbeddingSpace.exists?(left.id) }).to be(false)
    end

    it 'stays when only the key is replaced' do
      set_up
      kept = index(access_token: organisation.embedding_access_token)
      organisation.update!(active_embedding_space_id: kept.id)

      expect(save).to be_success
      expect(organisation.reload.active_embedding_space_id).to eq(kept.id)
      expect(vectors.size).to eq(1)
      expect(audit.sole.parameters).to include('token_rotated' => true)
    end

    it 'is no change when the stored key is kept' do
      set_up
      expect(save(values('openai'))).to be_success
      expect(organisation.reload.embedding_access_token).to start_with('sk-old')
      expect(audit).to be_empty
    end

    it 'of a package stays, is marked as left and is retired' do
      left = index(embedding_provider: 'vertex_ai', embedding_model: 'text-multilingual-embedding-002', embedding_dims: 768,
                   ai_credential_id: create(:ai_credential).id)
      organisation.update!(active_embedding_space_id: left.id)

      expect { expect(save).to be_success }.to have_enqueued_job(Embeddings::RetireSpaceJob).with(organisation.id, left.id)
      expect(organisation.reload.active_embedding_space_id).to be_nil
      expect(tenant { left.reload }.retired_at).to be_present
      expect(vectors).to eq([['vertex_ai', 'text-multilingual-embedding-002', 768]])
    end

    # Vectors nobody can name an access for would be served as if the new one had made them.
    it 'without an access of its own does not answer under the new name' do
      index.then { |space| tenant { space.delete } }
      expect(vectors.size).to eq(1)
      expect(save).to be_success
      expect(vectors).to be_empty
    end

    it 'of another organisation is never touched' do
      other = create(:organisation)
      foreign = ActsAsTenant.with_tenant(other) do
        create(:content_embedding, embeddable: create(:code_symbol, organisation: other), organisation: other)
      end
      save
      expect(ActsAsTenant.with_tenant(other) { ContentEmbedding.exists?(foreign.id) }).to be(true)
    end

    it 'under the same name with another access is refused' do
      tenant { create(:embedding_space, organisation:, ai_credential_id: create(:ai_credential, provider: 'openai').id) }
      expect { expect(save).to have_attributes(success?: false, code: :conflict) }.not_to have_enqueued_job
      expect(organisation.reload).not_to be_ai_own_search_stored
    end
  end

  describe 'on an installation whose operator checks the index' do
    before { allow(Embeddings::Installation).to receive(:installed?).and_return(true) }

    it 'leaves a second build of an index that exists to the operator' do
      index
      allow(Embeddings::Installation).to receive(:tracked?).and_return(false)
      expect(save).to have_attributes(success?: false, code: :operator_required)
      expect(vectors.size).to eq(1)
      expect(organisation.reload).not_to be_ai_own_search_stored
    end

    it 'stores only the access where the operator has taken charge of this index' do
      set_up
      active = index
      organisation.update!(active_embedding_space_id: active.id)
      allow(Embeddings::Installation).to receive(:tracked?).and_return(true)

      expect { expect(save(values('openai', embedding_access_token: key, embedding_dims: 1024))).to be_success }.not_to have_enqueued_job
      expect(organisation.reload).to have_attributes(embedding_dims: 1024, active_embedding_space_id: active.id)
      expect(vectors.size).to eq(1)
    end
  end
end
