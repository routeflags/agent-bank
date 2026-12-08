require "spec_helper"

describe "routes for the second login step", type: :routing do

  it "routes the Devise sign-in POST to the sessions controller, so that the second factor is not bypassed" do
    expect(post("/people/login")).to route_to "sessions#create"
  end

  it "routes the one-time code form" do
    expect(get("/en/login/two_factor")).to route_to "sessions#two_factor", locale: "en"
  end

  it "routes the one-time code verification" do
    expect(post("/en/login/two_factor")).to route_to "sessions#verify_two_factor", locale: "en"
  end

  it "routes the two factor settings page" do
    expect(get("/en/testperson/settings/two_factor"))
      .to route_to "two_factor_settings#show", locale: "en", person_id: "testperson"
  end

  it "routes starting and disabling the second factor" do
    expect(post("/en/testperson/settings/two_factor"))
      .to route_to "two_factor_settings#create", locale: "en", person_id: "testperson"
    expect(post("/en/testperson/settings/two_factor/disable"))
      .to route_to "two_factor_settings#destroy", locale: "en", person_id: "testperson"
  end

  it "routes confirming the second factor" do
    expect(post("/en/testperson/settings/two_factor/confirm"))
      .to route_to "two_factor_settings#confirm", locale: "en", person_id: "testperson"
  end
end
