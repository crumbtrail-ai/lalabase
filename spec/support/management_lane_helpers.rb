# frozen_string_literal: true

# The lane beside a page of the management area (organisations/shared/_management_lane),
# asked for as a click on its link asks for it.
module ManagementLaneHelpers
  def management_lane(path)
    get path, headers: { 'Turbo-Frame' => 'management_lane' }
    Nokogiri::HTML(response.body).at_css('turbo-frame#management_lane > .management-lane')
  end
end
