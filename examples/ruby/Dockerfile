# Build from the repository root (see examples/compose.yaml), so that the Gemfile's
# path to ../../ruby resolves to the gem in this repository.

# rbtree, a dependency of google-cloud-firestore, compiles a C extension, so install the gems
# on the full image, which has a compiler, and run them on the slim one.
FROM ruby:3.4 AS gems
WORKDIR /src/examples/ruby
COPY ruby /src/ruby
COPY examples/ruby/Gemfile examples/ruby/Gemfile.lock ./
RUN bundle config set --local frozen 'true' && bundle install

FROM ruby:3.4-slim
RUN useradd --create-home --shell /bin/sh app
COPY --from=gems /usr/local/bundle /usr/local/bundle
WORKDIR /src/examples/ruby
COPY ruby /src/ruby
COPY examples/ruby/Gemfile examples/ruby/Gemfile.lock examples/ruby/checkout.rb ./
USER app
CMD ["bundle", "exec", "ruby", "checkout.rb"]
