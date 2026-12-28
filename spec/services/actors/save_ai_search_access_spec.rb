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
    { embedding_credential_id: nil, embedding_provider: provider, embedding_api_base: nil, embedding_organization_id: nil, embedding_model: nil, embedding_dims: nil, **columns }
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

  # Two tabs: this one read the organisation before the other one stored an access.
  it 'refuses an answer that another admin overtook meanwhile' do
    judged = access(openai)
    Organisation.find(organisation.id).update!(embedding_provider: 'openai', embedding_access_token: "sk-other-#{'x' * 24}")
    expect(save(judged:)).not_to be_success
    expect(organisation.reload.embedding_access_token).to start_with('sk-other')
    expect(audit).to be_empty
  end

  # The key and its copy at the index are lost together, for instance with the secret they
  # were encrypted with.
  it 'replaces a key that cannot be read any more' do
    set_up
    left = index
    organisation.update!(active_embedding_space_id: left.id)
    tenant { EmbeddingSpace.where(id: left.id).update_all("access_token = 'no ciphertext'") }
    Organisation.where(id: organisation.id).update_all("embedding_access_token = 'no ciphertext'")
    organisation.reload

    expect(save).to be_success
    expect(organisation.reload).to have_attributes(embedding_access_token: key, active_embedding_space_id: nil)
    expect(audit.sole.parameters).to include('own_token_present' => true, 'token_rotated' => true)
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

    it 'reports another model with a kept key as no new key' do
      set_up(embedding_provider: 'openai_compatible', embedding_api_base: 'https://ki.example.com/v1', embedding_model: 'bge-m3', embedding_dims: 1024)
      expect(save(values('openai_compatible', embedding_api_base: 'https://ki.example.com/v1', embedding_model: 'e5', embedding_dims: 1024))).to be_success
      expect(audit.sole.parameters).to include('from_model' => 'bge-m3', 'to_model' => 'e5', 'own_token_present' => true, 'token_rotated' => false)
    end

    # The same access saved again after the package it stood beside is gone: nothing moved in
    # the form, but what answers is an index nobody can ask any more.
    it 'is left when it cannot be asked any more, although the access itself did not move' do
      set_up
      left = index(embedding_provider: 'vertex_ai', embedding_model: 'text-multilingual-embedding-002', embedding_dims: 768,
                   ai_credential_id: create(:ai_credential, :disabled).id)
      organisation.update!(active_embedding_space_id: left.id)
      expect(save).to be_success
      expect(organisation.reload.active_embedding_space_id).to be_nil
      expect(tenant { left.reload }.retired_at).to be_present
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

    it 'without an access goes under a typed name and length as well, and only under these' do
      Prosopite.pause do
        %w[bge-m3 e5].each do |model|
          index(embedding_provider: 'openai_compatible', embedding_model: model, embedding_dims: 1024).then { |space| tenant { space.delete } }
        end
      end
      expect(save(values('openai_compatible', embedding_access_token: key, embedding_api_base: 'https://ki.example.com/v1',
                                              embedding_model: 'bge-m3', embedding_dims: 1024))).to be_success
      expect(vectors).to eq([['openai_compatible', 'e5', 1024]])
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

  # Without a key of its own, over an account of the platform (Embeddings::PlatformOffers).
  describe 'an access of the platform' do
    let(:credential) { create(:ai_credential, region: 'eu', display_name: 'Example Search') }
    let(:platform) do
      values('openai', embedding_credential_id: credential.id, embedding_access_token: nil,
                       embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    end

    let!(:package) { create(:ai_package, :offering_search, embedding_credential: credential) }

    def active!(space) = organisation.update!(active_embedding_space_id: space.id)

    # The provider is asked in front of the lock, and its answer can take seconds.
    {
      'whose package was withdrawn' => ->(spec) { spec.package.update!(active: false) },
      'whose package searches with another model now' => ->(spec) { spec.package.update!(embedding_dims: 768) }
    }.each do |what, change|
      it "is not stored for an access #{what} while it was asked" do
        judged = access(platform)
        change.call(self)
        expect { expect(save(judged:)).to have_attributes(success?: false, code: :offer_gone) }.not_to have_enqueued_job
        expect(organisation.reload).not_to be_ai_own_search_stored
        expect(audit).to be_empty
      end
    end

    it 'is stored once more by the organisation that has it, also when its package is withdrawn' do
      organisation.update!(platform)
      package.update!(active: false)
      expect(save(platform)).to be_success
    end

    it 'is stored without a key and named in the protocol by the name of its recipient' do
      expect { expect(save(platform)).to be_success }.to have_enqueued_job(Embeddings::BackfillOrganisationJob).with(organisation).once
      expect(organisation.reload).to have_attributes(embedding_credential_id: credential.id, embedding_access_token: nil, ai_platform_search?: true)
      expect(audit.sole.parameters).to include('from_platform' => false, 'to_platform' => true, 'to_recipient' => 'OpenAI (GPT) – Example Search', 'own_token_present' => false)
      expect(audit.sole.parameters.to_json).not_to include(credential.id)
    end

    it 'takes the place of an own key, whose index and vectors go' do
      set_up
      active!(index)
      expect(save(platform)).to be_success
      expect(organisation.reload).to have_attributes(embedding_access_token: nil, active_embedding_space_id: nil)
      expect(vectors).to be_empty
      expect(audit.sole.parameters).to include('from_platform' => false, 'to_platform' => true, 'token_rotated' => true)
    end

    it 'makes room again for an own key and leaves its index marked as left' do
      organisation.update!(platform)
      left = index(ai_credential_id: credential.id)
      active!(left)
      expect { expect(save(values('openai', embedding_access_token: key, embedding_dims: 1024))).to be_success }
        .to have_enqueued_job(Embeddings::RetireSpaceJob).with(organisation.id, left.id)
      expect(organisation.reload).to have_attributes(embedding_credential_id: nil, embedding_access_token: key, active_embedding_space_id: nil)
      expect(tenant { left.reload }.retired_at).to be_present
    end

    it 'is no change when it is stored once more' do
      organisation.update!(platform)
      kept = index(ai_credential_id: credential.id)
      active!(kept)
      expect(save(platform)).to be_success
      expect(organisation.reload.active_embedding_space_id).to eq(kept.id)
      expect(vectors.size).to eq(1)
      expect(audit).to be_empty
    end

    # The package it was offered through was left a moment ago: same account, same model,
    # same length. Read and paid for once is enough.
    it 'keeps the index that a package with the same access filled' do
      kept = index(ai_credential_id: credential.id)
      active!(kept)
      expect { expect(save(platform)).to be_success }.not_to have_enqueued_job(Embeddings::RetireSpaceJob)
      expect(organisation.reload.active_embedding_space_id).to eq(kept.id)
      expect(vectors.size).to eq(1)
    end

    # The own key rested beside that package, with its index and the copy of the key in it.
    it 'keeps that index and still lets go of the one an own key filled' do
      set_up
      own = index(embedding_dims: 1024, access_token: organisation.embedding_access_token)
      kept = index(ai_credential_id: credential.id)
      active!(kept)
      expect(save(platform)).to be_success
      expect(organisation.reload.active_embedding_space_id).to eq(kept.id)
      expect(tenant { EmbeddingSpace.exists?(own.id) }).to be(false)
      expect(vectors).to eq([['openai', 'text-embedding-3-small', 1536]])
    end

    # An index has one name per model and length, and the account behind it is another one.
    it 'takes the name from an index that another account of the platform holds' do
      index(ai_credential_id: create(:ai_credential, region: 'eu').id)
      expect(save(platform)).to be_success
      expect(vectors).to be_empty
      expect(tenant { EmbeddingSpace.count }).to eq(0)
    end

    # The schema has the last word: a row with both would leave open who gets the texts.
    it 'never stands beside an own key' do
      set_up
      expect { organisation.update_columns(embedding_credential_id: credential.id) }.to raise_error(ActiveRecord::StatementInvalid, /organisations_one_search_access/)
    end
  end

  describe 'on an installation whose operator checks the index' do
    before { allow(Embeddings::Installation).to receive(:installed?).and_return(true) }

    def untracked = allow(Embeddings::Installation).to receive(:tracked?).and_return(false)

    it 'takes the first access of an organisation that never had an index' do
      untracked
      expect(save).to be_success
      expect(organisation.reload).to be_ai_own_search_stored
    end

    it 'counts an index that answers as one, also while it is empty' do
      set_up
      untracked
      organisation.update!(active_embedding_space_id: tenant { create(:embedding_space, organisation:) }.id)
      expect(save(values('openai', embedding_access_token: key, embedding_dims: 1024))).to have_attributes(code: :operator_required)
    end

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

    it 'deletes no index an own key left there, although the access of the platform goes on' do
      platform = values('openai', embedding_credential_id: create(:ai_credential, region: 'eu').id, embedding_access_token: nil,
                                  embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
      organisation.update!(platform)
      index(embedding_dims: 1024, access_token: key)
      organisation.update!(active_embedding_space_id: index(ai_credential_id: platform[:embedding_credential_id]).id)
      allow(Embeddings::Installation).to receive(:tracked?).and_return(true)
      expect(save(platform)).to be_success
      expect(vectors.size).to eq(2)
    end

    # Whether the two can stand beside each other is judged on the operator's page.
    it 'does not refuse there for an index of the same name with another access' do
      allow(Embeddings::Installation).to receive(:tracked?).and_return(true)
      tenant { create(:embedding_space, organisation:, ai_credential_id: create(:ai_credential, provider: 'openai').id) }
      expect(save).to be_success
      expect(organisation.reload).to be_ai_own_search_stored
    end
  end
end
