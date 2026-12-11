#!/bin/bash

# aws s3 sync lumori-web-page s3://<YOUR_BUCKET_NAME> --region eu-west-1 --delete --exclude ".git/*" --exclude ".gitignore" --exclude "-claude/*"