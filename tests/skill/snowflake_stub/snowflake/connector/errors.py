class Error(Exception):
    def __init__(self, msg="", errno=None):
        super().__init__(msg)
        self.errno = errno


class ProgrammingError(Error):
    pass
