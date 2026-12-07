FROM nginx:alpine
RUN apk add --no-cache openssl tzdata curl \
 && rm -f /etc/nginx/conf.d/default.conf
COPY nginx/nginx.conf /etc/nginx/nginx.conf
COPY nginx/hls.js /etc/nginx/hls.js
COPY nginx/entrypoint.sh /entrypoint.sh
COPY nginx/reload-config.sh /usr/local/bin/reload-config.sh
RUN chmod +x /entrypoint.sh /usr/local/bin/reload-config.sh \
 && mkdir -p /var/cache/nginx/hls /app/config/tokens
EXPOSE 8080
ENTRYPOINT ["/entrypoint.sh"]
CMD ["nginx", "-g", "daemon off;"]
