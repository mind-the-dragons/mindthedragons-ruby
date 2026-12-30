# frozen_string_literal: true

module MindTheDragons
  # Which Hatchling this is, and its version. It is sent with every request to the ingest service,
  # in the header "X-MTD-SDK", so that Mind the Dragons can see which servers run an old version.
  # It says nothing about the customer's server. Raise the version with every change to the code.
  SDK = "hatchling-ruby"
  VERSION = "0.1.1"
end
