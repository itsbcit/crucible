# frozen_string_literal: true

require 'digest'
require 'shellwords'

# Content fingerprints, so a scheduled rebuild that produced nothing new does
# not republish.
#
# Every build stamps a new build_id label, so a rebuild of unchanged content is
# still a new image digest. Republishing it daily moved every tag to a new
# digest, which made "did the image change?" checks downstream (e.g. pgsql-bby's
# quadlet playbook comparing image IDs) fire every day, and pushed out older
# b<id> tags under Harbor's keep-the-last-30 retention.
#
# The fingerprint covers the rendered Containerfile without its build_id line
# (so a CMD or ENV change counts), the digest of every base image it builds
# FROM, and the image's installed package list. It is stored as an image label
# at build time; rake push compares it with the label on each published tag.
#
# The base digests catch upstream rebuilds that no package manager sees. Docker
# Hub's tomcat and eclipse-temurin images unpack the JDK and Tomcat from
# tarballs, so a re-release of tomcat:9.0.124-jdk17 with a patched JDK and no
# dpkg changes left the fingerprint unchanged, and the rebuild with the fixed
# JDK was never published.

FINGERPRINT_LABEL = 'crucible.fingerprint'

# First package manager found wins. An image with none, or without sh, gets no
# fingerprint and is always pushed.
PACKAGE_LIST_COMMAND = 'if command -v apk >/dev/null 2>&1; then apk info -v; ' \
                       'elif command -v rpm >/dev/null 2>&1; then rpm -qa; ' \
                       'elif command -v dpkg-query >/dev/null 2>&1; then dpkg-query -W; ' \
                       'else exit 1; fi'

# Returns the fingerprint of a built image, or nil when it cannot be computed.
def image_fingerprint(image)
  return nil if image.image_id.nil? || !File.exist?(image.dockerfile)

  containerfile = File.readlines(image.dockerfile).reject { |line| line.include?('build_id') }.join

  bases = []
  base_image_refs(containerfile).each do |ref|
    digest = ref.include?('$') ? nil : base_image_digest(ref)
    if digest.nil?
      puts "Cannot resolve base image #{ref}: no fingerprint, it will always be pushed.".yellow
      return nil
    end
    puts "Base image: #{ref}@#{digest}"
    bases << "#{ref}@#{digest}\n"
  end

  packages = `podman run --rm --entrypoint sh #{image.image_id} -c #{Shellwords.escape(PACKAGE_LIST_COMMAND)} 2>/dev/null`
  return nil unless $?.success? && !packages.strip.empty?

  Digest::SHA256.hexdigest(containerfile + bases.join + packages.lines.sort.join)
end

# The external images a Containerfile builds FROM, in order, without
# duplicates. Skips "scratch" and earlier build stages named with AS. A ref
# using an ARG ("$VAR") is returned as written; it cannot be resolved here.
def base_image_refs(containerfile)
  stages = []
  refs = []
  containerfile.each_line do |line|
    words = line.strip.split
    next unless words.first&.casecmp?('FROM')

    args = words.drop(1).reject { |word| word.start_with?('--') }
    ref = args.first
    next if ref.nil?

    as_index = args.index { |word| word.casecmp?('AS') }
    stage = as_index ? args[as_index + 1] : nil
    unless ref.casecmp?('scratch') || stages.any? { |name| name.casecmp?(ref) } || refs.include?(ref)
      refs << ref
    end
    stages << stage if stage
  end
  refs
end

# Digest of a base image in local storage (the build has just pulled it), or
# its image ID when it has no digest (built locally, never pushed); nil when
# it is not there.
def base_image_digest(ref)
  out = `podman image inspect --format '{{.Digest}} {{.Id}}' #{Shellwords.escape(ref)} 2>/dev/null`.strip
  return nil unless $?.success? && !out.empty?

  digest, id = out.split
  digest.nil? || digest.empty? || digest == '<none>' ? id : digest
end

# Fingerprint label on a local image, or nil.
def local_fingerprint(image_id)
  label = `podman image inspect --format '{{index .Config.Labels "#{FINGERPRINT_LABEL}"}}' #{image_id} 2>/dev/null`.strip
  label.empty? || label == '<no value>' ? nil : label
end

# Fingerprint label on a published tag, read with skopeo (no pull), or nil
# when the tag does not exist, has no label, or cannot be read.
def remote_fingerprint(ron_name_tag)
  label = `skopeo inspect --no-tags --format '{{index .Labels "#{FINGERPRINT_LABEL}"}}' docker://#{ron_name_tag} 2>/dev/null`.strip
  $?.success? && !label.empty? && label != '<no value>' ? label : nil
end
