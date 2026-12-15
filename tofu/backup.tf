# Final: off-site backups. A private bucket in OCI Object Storage (Always Free: 20 GB), outside the
# servers, so the data survives the loss of a whole server. Written by the backup role (Ansible).
data "oci_objectstorage_namespace" "ns" {
  compartment_id = var.compartment_ocid
}

locals {
  namespace         = data.oci_objectstorage_namespace.ns.namespace
  objectstorage_url = "https://objectstorage.${var.region}.oraclecloud.com"
}

resource "oci_objectstorage_bucket" "backups" {
  compartment_id = var.compartment_ocid
  namespace      = local.namespace
  name           = "taskflow-backups"
  access_type    = "NoPublicAccess"
  # every overwrite keeps the old version: a broken server cannot destroy older backups
  versioning    = "Enabled"
  freeform_tags = { project = "taskflow" }

  # backups must outlive the servers: 'make down' / 'make rebuild' leave the bucket alone
  # (tofu destroy -exclude), and a plain 'tofu destroy' stops here instead of deleting it
  lifecycle {
    prevent_destroy = true
  }
}

# Servers get a write-only link: they can upload new backups, but cannot read, list or delete them.
resource "oci_objectstorage_preauthrequest" "backup_write" {
  namespace    = local.namespace
  bucket       = oci_objectstorage_bucket.backups.name
  name         = "taskflow-servers-write"
  access_type  = "AnyObjectWrite"
  time_expires = var.backup_link_expires
}

# Read link for the restore (ansible/restore.yml) - used from the laptop, never stored on a server.
resource "oci_objectstorage_preauthrequest" "backup_read" {
  namespace             = local.namespace
  bucket                = oci_objectstorage_bucket.backups.name
  name                  = "taskflow-restore-read"
  access_type           = "AnyObjectRead"
  bucket_listing_action = "Deny"
  time_expires          = var.backup_link_expires
}
