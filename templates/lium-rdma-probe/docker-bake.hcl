variable "VERSION" {
    default = "0.0.2"
}

target "default" {
    # The templates directory, so the Dockerfile can take lium-cluster/lium-fabric-env.py as is.
    context = ".."
    dockerfile = "lium-rdma-probe/Dockerfile"
    tags = ["daturaai/lium-rdma-probe:${VERSION}"]
    # amd64 only: ARM nodes get the separate "arm64" tag below.
    platforms = ["linux/amd64"]
}

# GB10 / DGX Spark (aarch64): a separate tag, so the x86 image above is not rebuilt.
target "arm64" {
    inherits = ["default"]
    tags = ["daturaai/lium-rdma-probe:${VERSION}-arm64"]
    platforms = ["linux/arm64"]
}
