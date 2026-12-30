import pytest
from pydantic import ValidationError

from snowtrino.schemas import QueryRequest


def test_query_must_not_be_blank():
    assert QueryRequest(sql="SELECT 1").sql == "SELECT 1"
    with pytest.raises(ValidationError):
        QueryRequest(sql="  ")
