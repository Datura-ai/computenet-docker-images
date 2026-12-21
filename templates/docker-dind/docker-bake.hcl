variable "VERSION" {
    default = "0.0.4"
}

target "default" {
    dockerfile = "Dockerfile"
    tags = ["daturaai/dind:${VERSION}"]
    # arm64 for GB10 / Grace hosts (the pytorch -lium4 arm64 build is based on it); 0.0.3 and earlier are amd64 only
    platforms = ["linux/amd64", "linux/arm64"]
    contexts = {
        scripts = "../../scripts"
        proxy = "../../scripts/proxy"
    }
    args = {
        VERSION = "${VERSION}"
    }
}