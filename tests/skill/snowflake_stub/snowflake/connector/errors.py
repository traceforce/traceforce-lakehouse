class Error(Exception):
    def __init__(self, msg="", errno=None):
        super().__init__(msg)
        self.errno = errno


class DatabaseError(Error):
    pass


class OperationalError(DatabaseError):
    pass


class ProgrammingError(DatabaseError):
    pass
