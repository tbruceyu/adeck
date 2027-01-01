fn main() {
    adeck_daemon::cli::run_entrypoint_with_cloud(adeck_daemon::cloud_ext::noop_cloud_factory());
}
