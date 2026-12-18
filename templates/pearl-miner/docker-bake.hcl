variable "IMAGE_NAME" {
    default = "daturaai/pearl-miner"
}

variable "RELEASE" {
    default = "0.6.0"
}

target "default" {
    dockerfile = "Dockerfile"
    # arm64 runs KRig instead of PeakMiner (see the Dockerfile); amd64 is unchanged.
    platforms = ["linux/amd64", "linux/arm64"]
    tags = ["${IMAGE_NAME}:${RELEASE}"]
}
