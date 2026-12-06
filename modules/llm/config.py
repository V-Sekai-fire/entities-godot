def can_build(env, platform):
    # The web code path does not compile against the vendored llama.cpp, and Android runners have no glslc.
    return platform not in ("web", "android")


def configure(env):
    pass


def get_doc_classes():
    return ["LLMModel", "LLMContext", "LLMChat", "LLMServer"]


def get_doc_path():
    return "doc_classes"
