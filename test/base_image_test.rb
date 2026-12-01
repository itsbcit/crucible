# frozen_string_literal: true

require_relative 'test_helper'

# Base image digests are part of the fingerprint, so an upstream rebuild that
# no package manager sees (e.g. a JDK unpacked from a tarball) still counts as
# a change.
class BaseImageRefsTest < Minitest::Test
  def test_single_from
    assert_equal ['docker.io/library/tomcat:9.0.124-jdk17'],
                 base_image_refs("FROM docker.io/library/tomcat:9.0.124-jdk17\nRUN true\n")
  end

  def test_platform_flag_and_stages
    containerfile = <<~CF
      FROM --platform=linux/amd64 golang:1.27 AS builder
      RUN go build
      from cgr.dev/chainguard/wolfi-base as runtime
      COPY --from=builder /out /out
      FROM builder AS test
      FROM Runtime
    CF
    assert_equal %w[golang:1.27 cgr.dev/chainguard/wolfi-base], base_image_refs(containerfile)
  end

  def test_scratch_and_duplicates
    containerfile = "FROM alpine:3 AS a\nFROM alpine:3 AS b\nFROM scratch\n"
    assert_equal ['alpine:3'], base_image_refs(containerfile)
  end

  def test_arg_ref_returned_as_written
    assert_equal ['${BASE}'], base_image_refs("ARG BASE=alpine:3\nFROM ${BASE}\n")
  end
end

class BaseImageFingerprintTest < Minitest::Test
  Image = Struct.new(:image_id, :dockerfile)

  def setup
    super
    File.write('Containerfile', "FROM base:1\nLABEL build_id=\"7\"\nRUN true\n")
    @image = Image.new('id', 'Containerfile')
    @digests = { 'base:1' => 'sha256:aaa' }
    test = self
    define_singleton_method(:base_image_digest) { |ref| test.instance_variable_get(:@digests)[ref] }
    # The package list query: answer it and leave $? successful.
    define_singleton_method(:`) do |_cmd|
      Kernel.send(:`, 'true')
      "pkg-a 1\npkg-b 2\n"
    end
  end

  def fingerprint
    out = nil
    capture_io { out = image_fingerprint(@image) }
    out
  end

  def test_base_digest_changes_fingerprint
    first = fingerprint
    refute_nil first
    assert_equal first, fingerprint

    @digests['base:1'] = 'sha256:bbb'
    refute_equal first, fingerprint
  end

  def test_unresolved_base_means_no_fingerprint
    @digests.clear
    assert_nil fingerprint
  end

  def test_arg_base_means_no_fingerprint
    File.write('Containerfile', "ARG BASE=base:1\nFROM $BASE\n")
    assert_nil fingerprint
  end
end
