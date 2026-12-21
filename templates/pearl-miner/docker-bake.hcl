variable "IMAGE_NAME" {
    default = "daturaai/pearl-miner"
}

variable "RELEASE" {
    default = "0.6.0"
}

target "default" {
    dockerfile = "Dockerfile"
    platforms = ["linux/amd64"]
    tags = ["${IMAGE_NAME}:${RELEASE}"]
}

# A separate tag, not one multi-arch tag: arm64 runs KRig instead of PeakMiner (see the Dockerfile), and the
# x86 fleet stays on its own tag untouched.
target "arm64" {
    dockerfile = "Dockerfile"
    platforms = ["linux/arm64"]
    tags = ["${IMAGE_NAME}:${RELEASE}-arm64"]
}
