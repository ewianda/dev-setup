IMAGE := dev-setup-test

.PHONY: test shell clean

# Build the image and run the in-container smoke test.
test:
	docker build -t $(IMAGE) .
	docker run --rm $(IMAGE)

# Drop into an interactive shell in the test image for debugging.
shell:
	docker build -t $(IMAGE) .
	docker run --rm -it --entrypoint bash $(IMAGE)

clean:
	-docker rmi $(IMAGE)
