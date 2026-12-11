namespace :free_bot do
  namespace :sandbox do
    desc "Build the free-agent session image (optionally pass a different image tag)"
    task :build, [:image] => :environment do |_, args|
      image = args[:image].presence || FreeBot.config.docker_image
      abort "Specify an image tag" if image.blank?
      context = Rails.root.join("docker/free_bot")
      abort "Run the free_bot:install generator to create #{context}/Dockerfile" unless context.join("Dockerfile").file?
      abort "Could not build #{image}" unless system("docker", "build", "--tag", image, context.to_s)
    end
  end
end
