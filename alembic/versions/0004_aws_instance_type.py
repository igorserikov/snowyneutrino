"""Add AWS node and S3 configuration to clusters."""
from alembic import op
import sqlalchemy as sa

revision = "0004_aws_instance_type"
down_revision = "0003_stages"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("clusters", sa.Column("aws_instance_type", sa.String(32), nullable=False,
                                        server_default="m6i.xlarge"))
    op.add_column("clusters", sa.Column("aws_s3_bucket", sa.String(63), nullable=True))


def downgrade():
    op.drop_column("clusters", "aws_s3_bucket")
    op.drop_column("clusters", "aws_instance_type")
