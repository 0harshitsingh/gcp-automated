terraform {
  backend "gcs" {}   # bucket and prefix are passed by the workflow at init time
}
