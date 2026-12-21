#!/bin/bash

# Reaches Elasticsearch through a port-forward: its ingress is off by default (GAZ-271).
# Gazelle runs Elasticsearch with its own security off, so no login is needed.
LOCAL_PORT="${LOCAL_PORT:-19200}"
INDEX_NAME="my_index"                      # Name of the index to create

kubectl port-forward -n infra svc/infra-elasticsearch "$LOCAL_PORT:9200" >/dev/null 2>&1 &
PF_PID=$!
trap 'kill $PF_PID 2>/dev/null' EXIT
for _ in $(seq 1 20); do
  curl -s "http://localhost:$LOCAL_PORT" >/dev/null 2>&1 && break
  sleep 0.5
done
ELASTICSEARCH_HOST="localhost:$LOCAL_PORT"

# Step 1: Create an Index
echo "Creating index '$INDEX_NAME'..."
curl -s -X PUT "http://$ELASTICSEARCH_HOST/$INDEX_NAME" -H "Content-Type: application/json" -d'
{
  "settings": {
    "number_of_shards": 1,
    "number_of_replicas": 1
  }
}'

# Check if the index was created successfully
if [ $? -eq 0 ]; then
  echo "Index '$INDEX_NAME' created successfully."
else
  echo "Failed to create index '$INDEX_NAME'."
  exit 1
fi

# Step 2: Add Sample Data
echo "Adding sample data to '$INDEX_NAME'..."
curl -s -X POST "http://$ELASTICSEARCH_HOST/$INDEX_NAME/_doc/1" -H "Content-Type: application/json" -d'
{
  "name": "John Doe",
  "age": 30,
  "city": "New York"
}'

curl -s -X POST "http://$ELASTICSEARCH_HOST/$INDEX_NAME/_doc/2" -H "Content-Type: application/json" -d'
{
  "name": "Jane Smith",
  "age": 25,
  "city": "Los Angeles"
}'

# Check if the data was added successfully
if [ $? -eq 0 ]; then
  echo "Sample data added to '$INDEX_NAME' successfully."
else
  echo "Failed to add sample data to '$INDEX_NAME'."
  exit 1
fi

# Step 3: Query the Data
echo "Querying data from '$INDEX_NAME'..."
curl -s -X GET "http://$ELASTICSEARCH_HOST/$INDEX_NAME/_search"

# Check if the query was successful
if [ $? -eq 0 ]; then
  echo "Data queried successfully."
else
  echo "Failed to query data from '$INDEX_NAME'."
  exit 1
fi
