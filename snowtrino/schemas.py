from pydantic import BaseModel, Field, field_validator


class QueryRequest(BaseModel):
    sql: str = Field(min_length=1, max_length=100_000)

    @field_validator("sql")
    @classmethod
    def sql_not_blank(cls, value: str) -> str:
        if not value.strip():
            raise ValueError("SQL must not be blank")
        return value
