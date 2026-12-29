# frozen_string_literal: true

# A part of the AI access that is set up by itself ("Inhalte finden", "Diktieren"): the
# lane beside the table of the areas on "Zugang", and a page below it for whoever opens
# the address by itself (ai_settings/_lane draws both).
#
# For the children of Organisations::AiSettingsController, whose lookup of the
# organisation, rights and loaders they use. The including controller defines #load_lane,
# what its template reads. That must not ask a provider: the lane opens at a click.
module AiAccessLane
  extend ActiveSupport::Concern

  included do
    before_action :authorize_access_change, except: :show
    helper_method :in_lane?, :editable?
  end

  def show
    load_access
    # While nothing is set up there is no table to stand beside.
    return redirect_to(access_page) unless @access_set_up

    load_lane
  end

  private

  # The parent asks for the right to look. Everything beside #show belongs to a write.
  def authorize_access_change
    authorize @organisation, :update?, policy_class: AiSettingsPolicy
  end

  # A form in the lane leaves its frame, because a save draws the whole page again, and a
  # request that leaves the frame does not name it. So the form says where it stands.
  def in_lane?
    turbo_frame_request? || params[:lane].present?
  end

  # Is there a form at all?
  def editable?
    @access_set_up
  end

  # The page this stands on.
  def access_page
    organisation_ai_settings_path(@organisation)
  end

  # The form again with its reason and what was typed. The organisation is read again: the
  # actor may have assigned what it then refused. Where there is no form any more, the page
  # says it.
  def refuse(message)
    @problem = message
    set_organisation
    load_access
    return redirect_to(access_page, alert: message, status: :see_other) unless editable?

    load_lane
    return render(:show, formats: :html, status: :unprocessable_content) unless in_lane?

    # The whole lane, because its head says what is stored.
    render turbo_stream: turbo_stream.update('management_lane', template: "#{controller_path}/show"), status: :unprocessable_content
  end
end
